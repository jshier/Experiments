import BytesTestSupport
import Comparing
import CReferences
import Foundation
import HTTP1
import HTTPBytes
import RustReferences
import ZigReferences

// HTTP/1 heads and chunked bodies: HTTPBytes' own benchmarks' texts.

/// Heads one after another, as a connection receives them, and where each starts.
final class HeadCorpus: Sendable {
    let bytes: Fixed<UInt8>
    let offsets: Fixed<Int>

    init(_ bytes: [UInt8]) {
        var offsets: [Int] = [], start = 0, index = 0
        while index + 4 <= bytes.count {
            if bytes[index] == 0x0D, bytes[index + 1] == 0x0A, bytes[index + 2] == 0x0D, bytes[index + 3] == 0x0A {
                offsets.append(start)
                index += 4
                start = index
            } else {
                index += 1
            }
        }
        self.bytes = Fixed(bytes, padding: 64)
        self.offsets = Fixed(offsets)
    }

    convenience init(set: String, _ file: String) {
        try! self.init([UInt8](Data(contentsOf: TestData.file(set: set, name: file))))
    }

    convenience init(repeating head: String, count: Int) { self.init(Array(String(repeating: head, count: count).utf8)) }
}

let requests = Lazy { HeadCorpus(set: "http-corpus", "requests.http1") }
let responses = Lazy { HeadCorpus(set: "http-corpus", "responses.http1") }
let top1kRequests = Lazy { HeadCorpus(set: "http-top1k", "requests.http1") }
let top1kResponses = Lazy { HeadCorpus(set: "http-top1k", "responses.http1") }
private let tinyRequests = Lazy { HeadCorpus(repeating: "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n", count: 1_000) }
private let longFields = Lazy {
    let value = String(repeating: "v", count: 128)
    return HeadCorpus(repeating: "GET /resource HTTP/1.1\r\n" + (0..<20).map { "X-Field-\($0): \(value)\r\n" }.joined() + "\r\n", count: 1_000)
}

/// One of top-1k's requests has a target of 57 KB.
private let largeLimits = HTTP1ParserOptions(maximumHeadByteCount: 128 << 10, maximumTargetByteCount: 64 << 10)

@inline(__always)
private func foldField(_ hash: UInt64, _ field: HTTPFieldView, from start: UInt64) -> UInt64 {
    fold(hash, (address(field.name) &- start) ^ UInt64(field.name.byteCount) << 24 ^ UInt64(field.value.byteCount) << 40)
}

@inline(never)
private func readRequest(_ bytes: RawSpan, _ options: HTTP1ParserOptions, _ hash: inout UInt64) -> Bool {
    var parser = HTTP1RequestParser(options: options), folded = hash, line: UInt64 = 0
    let start = address(bytes)
    do {
        while true {
            switch try parser.next(in: bytes) {
            case let .requestLine(request): line = UInt64(request.target.byteCount)
            case let .field(field): folded = foldField(folded, field, from: start)
            case let .end(count):
                hash = fold(fold(folded, line), UInt64(count))
                return true
            case .needsMore: return false
            }
        }
    } catch { return false }
}

@inline(never)
private func readResponse(_ bytes: RawSpan, _ options: HTTP1ParserOptions, _ hash: inout UInt64) -> Bool {
    var parser = HTTP1ResponseParser(options: options), folded = hash, line: UInt64 = 0
    let start = address(bytes)
    do {
        while true {
            switch try parser.next(in: bytes) {
            case let .statusLine(status): line = UInt64(status.status.code) ^ UInt64(status.reasonPhrase.byteCount) << 16
            case let .field(field): folded = foldField(folded, field, from: start)
            case let .end(count):
                hash = fold(fold(folded, line), UInt64(count))
                return true
            case .needsMore: return false
            }
        }
    } catch { return false }
}

private func readHeads(_ corpus: HeadCorpus, isResponse: Bool, _ options: HTTP1ParserOptions) -> UInt64 {
    let bytes = corpus.bytes.bytes, offsets = corpus.offsets
    var hash: UInt64 = 0
    for index in 0..<offsets.count {
        // Below `count`.
        let head = bytes.extracting(droppingFirst: unsafe offsets.memory[index])
        guard isResponse ? readResponse(head, options, &hash) : readRequest(head, options, &hash) else { return 0 }
    }
    return hash
}

private typealias HeadFunction = (UnsafePointer<CChar>?, Int, UnsafePointer<Int>?, Int) -> UInt64

private func headRow(_ name: String, _ corpus: Lazy<HeadCorpus>, heads: Int, isResponse: Bool = false, isLarge: Bool = false, refusing: Set<String> = []) -> Row {
    Row("HTTP/1 heads", name, per: "head", units: heads) {
        let corpus = corpus.value, options = isLarge ? largeLimits : HTTP1ParserOptions()
        precondition(corpus.offsets.count == heads)
        let rivals: [(String, HeadFunction)] = isResponse ? [
            ("cursed-http", cursed_responses), ("picohttpparser", pico_responses), ("llhttp", llhttp_responses), ("httparse", httparse_responses),
            ("hparse", hparse_responses), ("verilith-http", verilith_responses), ("verilith-http as httparse", verilith_httparse_responses),
        ] : [
            ("cursed-http", cursed_requests), ("picohttpparser", pico_requests), ("llhttp", llhttp_requests), ("httparse", httparse_requests),
            ("hparse", hparse_requests), ("verilith-http", verilith_requests), ("verilith-http as httparse", verilith_httparse_requests),
        ]
        return [Contestant("HTTPBytes") { readHeads(corpus, isResponse: isResponse, options) }] + rivals.map { name, read in
            // The corpus is never freed.
            let run = { unsafe read(corpus.bytes.characters, corpus.bytes.count, corpus.offsets.start, corpus.offsets.count) }
            guard refusing.contains(name) else { return Contestant(name, run: run) }
            var refused = 0
            for index in 0..<heads { refused += unsafe read(corpus.bytes.characters, corpus.bytes.count, corpus.offsets.start + index, 1) == 0 ? 1 : 0 }
            return Contestant(name, refusal: "it refuses \(refused) of the \(heads) heads", run: run)
        }
    }
}

var headRows: [Row] { [
    headRow("401 requests, 232 KB", requests, heads: 401),
    headRow("383 responses, 365 KB", responses, heads: 383, isResponse: true),
    headRow("top-1k, 3,533 requests", top1kRequests, heads: 3_533, isLarge: true, refusing: ["hparse", "verilith-http"]),
    headRow("top-1k, 2,054 responses", top1kResponses, heads: 2_054, isResponse: true, isLarge: true, refusing: ["hparse"]),
    headRow("tiny requests, 38 B", tinyRequests, heads: 1_000),
    headRow("requests of 20 fields of 128 B", longFields, heads: 1_000, refusing: ["verilith-http"]),
] }

// MARK: - Chunked bodies

/// Sizes that come to 1 MB: `size` each, or varied, from 16 B to 4 KB and in even measure for each power of two.
private func chunkSizes(_ size: Int?) -> [Int] {
    var generator = SplitMix64(seed: 2), left = 1 << 20, sizes: [Int] = []
    while left > 0 {
        let next = size ?? (16 << Int(generator.next() % 8)) + Int(generator.next() % 16)
        sizes.append(min(next, left))
        left -= sizes.last!
    }
    return sizes
}

/// 1 MB in chunks of `sizes`.
private func chunkedBody(_ sizes: [Int]) -> (body: [UInt8], text: Fixed<UInt8>) {
    var generator = SplitMix64(seed: 1)
    let body = (0..<(1 << 20)).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
    var text: [UInt8] = [], offset = 0
    for count in sizes {
        text += Array(String(count, radix: 16).utf8) + [0x0D, 0x0A] + body[offset..<offset + count] + [0x0D, 0x0A]
        offset += count
    }
    return (body, Fixed(text + Array("0\r\n\r\n".utf8), padding: 64))
}

@inline(never)
private func readChunked(_ text: Fixed<UInt8>, _ slices: inout UInt64) -> UInt64 {
    var decoder = HTTP1ChunkedDecoder(), unread = text.bytes, total: UInt64 = 0, hash: UInt64 = 0
    let start = address(unread)
    do {
        while true {
            var consumed = 0
            switch try decoder.next(in: unread, consumed: &consumed) {
            case let .data(data):
                total &+= UInt64(data.byteCount)
                hash = fold(hash, (address(data) &- start) ^ UInt64(data.byteCount) << 32)
            case .trailer: break
            case .end:
                slices = hash
                return total
            case .needsMore: return 0
            }
            unread = unread.extracting(droppingFirst: consumed)
        }
    } catch { return 0 }
}

private func chunkedRow(_ name: String, _ size: Int?) -> Row {
    let sizes = chunkSizes(size)
    return Row("Chunked body, 1 MB", name, per: "chunk", units: sizes.count) {
        let (body, text) = chunkedBody(sizes), copy = Fixed<UInt8>(repeating: 0, count: text.count + 64)
        // Every slice's place and length, or, of those that decode in place, every byte.
        var expected: UInt64 = 0
        precondition(readChunked(text, &expected) == UInt64(body.count))
        func slicing(_ name: String, _ read: @escaping (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<UInt64>?) -> UInt64) -> Contestant {
            var slices: UInt64 = 0
            return Contestant(name, run: { unsafe read(text.characters, text.count, &slices) }, answer: {
                let total = unsafe read(text.characters, text.count, &slices)
                return slices == expected ? total : 1
            })
        }
        func inPlace(_ name: String, _ read: @escaping (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?) -> UInt64) -> Contestant {
            // `copy` is as long as the text.
            let run = { unsafe UnsafeMutableRawPointer(copy.start).withMemoryRebound(to: CChar.self, capacity: copy.count) { unsafe read(text.characters, text.count, $0) } }
            return Contestant(name, run: run, answer: {
                // (Without what the one before left there, which is the same body.)
                unsafe copy.memory.update(repeating: 0)
                let total = run()
                return Array(copy.elements.prefix(body.count)) == body ? total : 1
            })
        }
        var slices: UInt64 = 0
        return [
            Contestant("HTTPBytes") { readChunked(text, &slices) },
            slicing("llhttp", llhttp_chunked), slicing("httparse's sizes", httparse_chunked),
            inPlace("picohttpparser (copies)", pico_chunked), inPlace("cursed-http (copies)", cursed_chunked), inPlace("verilith-http (copies)", verilith_chunked),
        ]
    }
}

var chunkedRows: [Row] { [chunkedRow("chunks of 64 B", 64), chunkedRow("chunks of 1 KB", 1 << 10), chunkedRow("chunks of 4 KB", 4 << 10), chunkedRow("chunks of 16 B to 4 KB, varied", nil)] }
