import Bytes
import BytesTestSupport
import HTTPBytes
import SwurlCore
import Testing

/// Keeps what it's given. Body spans are copied at `flush()`, not before, as a handler that writes them together would.
private struct Recorder: ~Copyable, ResponseHandler {
    var heads: [String] = []
    var body: [UInt8] = []
    var trailers: [String] = []
    private var pending: [(UnsafeRawPointer, Int)] = []

    mutating func receiveHead(_: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition {
        heads.append(String(decoding: bytes, as: UTF8.self))
        return .deliver
    }

    mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) {
        bytes.withUnsafeBytes { if let base = $0.baseAddress { pending.append((base, $0.count)) } }
    }

    mutating func receiveTrailer(_ field: HTTPFieldView) throws(TransferError) {
        trailers.append(String(decoding: field.name, as: UTF8.self) + "=" + String(decoding: field.value, as: UTF8.self))
    }

    mutating func flush() throws(TransferError) {
        for (base, count) in pending { body.append(contentsOf: UnsafeRawBufferPointer(start: base, count: count)) }
        pending.removeAll()
    }
}

private struct Outcome: Equatable {
    var heads: [String] = []
    var body: [UInt8] = []
    var trailers: [String] = []
    var isPersistent = false
    var leftover = 0
    var code: TransferErrorCode?
    var message = ""
}

/// Reads `response` in pieces of `size` bytes, then the connection's end if it isn't done.
private func read(_ response: [UInt8], piece size: Int, _ expectations: ResponseReader.Expectations = .init()) -> Outcome {
    var reader = ResponseReader(), buffer = ByteBuffer(capacity: 64), recorder = Recorder(), info = TransferInfo()
    reader.reset(expectations)
    var outcome = Outcome()
    do throws(TransferError) {
        var position = 0
        while position < response.count {
            let end = min(position + size, response.count)
            // As a socket would: only what fits.
            let count = min(end - position, buffer.availableCapacity)
            buffer.append(copying: response.span.bytes.extracting(position..<position + count))
            position += count
            try reader.process(&buffer, handler: &recorder, info: &info)
            if reader.isDone {
                outcome.leftover = buffer.unreadByteCount + response.count - position
                break
            }
        }
        if !reader.isDone { try reader.finish(handler: &recorder, info: info) }
    } catch {
        outcome.code = error.code
        outcome.message = error.message
    }
    outcome.heads = recorder.heads
    outcome.body = recorder.body
    outcome.trailers = recorder.trailers
    outcome.isPersistent = reader.isPersistent
    return outcome
}

/// The outcome, the same however the bytes arrive.
private func read(_ response: String, _ expectations: ResponseReader.Expectations = .init(), sourceLocation: SourceLocation = #_sourceLocation) -> Outcome {
    let bytes = [UInt8](response.utf8)
    let whole = read(bytes, piece: bytes.count, expectations)
    for size in [1, 2, 3, 7, 16, 61] {
        var pieces = read(bytes, piece: size, expectations)
        // How much had arrived when it failed isn't part of the outcome.
        if whole.code != nil { (pieces.body, pieces.message) = (whole.body, whole.message) }
        #expect(pieces == whole, "in pieces of \(size)", sourceLocation: sourceLocation)
    }
    return whole
}

@Suite struct ResponseReaderTests {
    @Test func bodiesAreFramedByTheirFields() {
        let length = read("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhelloHTTP/1.1")
        #expect(length.body == Array("hello".utf8) && length.isPersistent && length.leftover == 8)
        let chunked = read("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;a=b\r\nhello\r\n10\r\n0123456789abcdef\r\n0\r\nX-T: 1\r\n\r\n")
        #expect(chunked.body == Array("hello0123456789abcdef".utf8) && chunked.trailers == ["X-T=1"] && chunked.isPersistent)
        let close = read("HTTP/1.1 200 OK\r\n\r\nuntil the end")
        #expect(close.body == Array("until the end".utf8) && !close.isPersistent && close.code == nil)
        let old = read("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok")
        #expect(old.body == Array("ok".utf8) && !old.isPersistent)
    }

    @Test func aLengthPastSixtyThreeBits() {
        // No number to go by: until the connection ends, as curl.
        let huge = read("HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999\r\n\r\nall of it")
        #expect(huge.body == Array("all of it".utf8) && !huge.isPersistent && huge.code == nil)
    }

    @Test func responsesWithoutBodies() {
        for status in ["204 No Content", "304 Not Modified"] {
            let response = read("HTTP/1.1 \(status)\r\nContent-Length: 5\r\n\r\nhello")
            #expect(response.body.isEmpty && response.leftover == 5)
        }
        var head = ResponseReader.Expectations()
        head.isHead = true
        #expect(read("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n", head) == Outcome(heads: ["HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"], isPersistent: true))
    }

    @Test func interimResponsesComeFirst() {
        let response = read("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: x\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n!")
        #expect(response.heads.count == 3 && response.body == [0x21])
    }

    @Test func whatClientsDecodeThatServersShouldNotSend() {
        // Chunked in HTTP/1.0: its framing isn't content.
        #expect(read("HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n0\r\n\r\n").body == Array("ab".utf8))
        #expect(read("HTTP/1.1 200 OK\r\nTransfer-Encoding: identity\r\n\r\nab").body == Array("ab".utf8))
        // Both framings: the coding counts, and the connection isn't kept.
        let both = read("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 99\r\n\r\n2\r\nab\r\n0\r\n\r\n")
        #expect(both.body == Array("ab".utf8) && !both.isPersistent)
    }

    @Test(arguments: [
        ("", TransferErrorCode.gotNothing),
        ("HTTP/1.1 20", .gotNothing),
        ("HTTP/1.1 100 Continue\r\n\r\n", .gotNothing),
        ("HTTP/1.1 100 Continue\r\n\r\nnothing", .weirdServerReply),
        ("HTTP/1.1 200 OK\r\nContent-Le", .receiveError),
        ("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhel", .partialFile),
        ("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel", .partialFile),
        ("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nxyz\r\n", .receiveError),
        ("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n", .badContentEncoding),
        ("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!", .weirdServerReply),
        ("HTTP/1.1 200 OK\r\nContent-Length: -5\r\n\r\n", .weirdServerReply),
        ("HTTP/1.1 302 Found\r\nLocation: /a\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n", .weirdServerReply),
        ("<html>not a response</html>", .unsupportedProtocol),
        ("HTTP/7.0 200 OK\r\n\r\n", .unsupportedProtocol),
        ("HTTP/1.1 200 OK\r\nno colon\r\n\r\n", .weirdServerReply),
        ("HTTP/1.1 200 OK\r\nA: b\0c\r\n\r\n", .weirdServerReply),
        ("HTTP/1.1 200 OK\r\nTransfer-Encod\ring: chunked\r\n\r\n", .weirdServerReply),
        ("HTTP/1.1 200 OK\r\nA : b\rc\r\n\r\n", .weirdServerReply),
    ])
    func brokenResponses(_ response: String, _ code: TransferErrorCode) { #expect(read(response).code == code) }

    /// Heads servers get wrong are read all the same, and shown as they were sent.
    @Test(arguments: [
        "A: x\r\n  folded\r\n", "A : x\r\n", "\u{8A}mpty: 1\r\n", "A: \u{18}b\r\n", "A b: c\r\n", "A: b\r\n\tc\r\n\td\r\n", ",A: b\r\n", "A: b\n c\n",
    ])
    func oddFields(_ field: String) {
        let head = "HTTP/1.1 200 OK\r\n\(field)Content-Length: 2\r\n\r\n"
        let response = read(head + "ok")
        #expect(response.code == nil && response.body == Array("ok".utf8) && response.heads == [head])
    }

    /// What a repair changes must not make a field of framing out of something else.
    @Test func repairedNamesFrameNothing() {
        let response = read("HTTP/1.1 200 OK\r\nContent\u{80}Length: 1\r\nContent-Length: 2\r\n\r\nok")
        #expect(response.body == Array("ok".utf8))
    }

    @Test func rawKeepsTheFraming() {
        var raw = ResponseReader.Expectations()
        raw.keepsFraming = true
        #expect(read("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n", raw).body == Array("5\r\nhello\r\n0\r\n\r\n".utf8))
    }

    @Test func theLargestBodyAccepted() {
        var small = ResponseReader.Expectations()
        small.maximumBodyByteCount = 4
        #expect(read("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", small).code == .fileSizeExceeded)
        #expect(read("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nfour", small).code == nil)
        #expect(read("HTTP/1.1 200 OK\r\n\r\nhello", small).code == .fileSizeExceeded)
    }

    /// What old servers write after a chunk's size is passed over, and nothing more is asked on that connection.
    @Test func looseChunkSizes() {
        let head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
        for (line, isPersistent) in [("5", true), ("5;a=b", true), ("5;a=\"b c\"", true), ("5  ", false), ("5\t", false), ("5;", false), ("5 junk", false), ("5;a=b ", false)] {
            let response = read(head + "\(line)\r\nhello\r\n0\r\n\r\n")
            #expect(response.body == Array("hello".utf8) && response.code == nil && response.isPersistent == isPersistent, "\(line.debugDescription)")
        }
        for line in [" 5", "5g", "5 \r", "5 \0", "0000000000000005"] { #expect(read(head + "\(line)\r\nhello\r\n0\r\n\r\n").code == .receiveError, "\(line.debugDescription)") }
        // Any number of extensions.
        #expect(read(Array((head + String(repeating: "1;\(String(repeating: "a", count: 1000))\r\nx\r\n", count: 200) + "0\r\n\r\n").utf8), piece: 4096).body.count == 200)
    }

    /// As many trailers as fields in a head, each of which may be larger than what the buffer has room for.
    @Test func trailersHaveAHeadsLimits() {
        let head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n"
        func trailers(_ count: Int, size: Int = 1) -> [UInt8] { Array((head + String(repeating: "X: \(String(repeating: "y", count: size))\r\n", count: count) + "\r\n").utf8) }
        for (count, size) in [(5000, 1), (290, 1000), (3, 90_000)] {
            let response = read(trailers(count, size: size), piece: 4096)
            #expect(response.code == nil && response.trailers.count == count && response.isPersistent, "\(count) of \(size) bytes")
        }
        let (many, large) = (read(trailers(5001), piece: 4096), read(trailers(320, size: 1000), piece: 4096))
        #expect(many.code == .tooLarge && many.message == "Too many response headers, 5000 is max" && large.code == .receiveError)
        #expect(read(head + "no colon\r\n\r\n").code == .weirdServerReply)
    }

    /// What can't become a status line is known for what it is at once, and waited for until then.
    @Test func answersThatArentHTTP() {
        var any = ResponseReader.Expectations()
        any.acceptsHeadless = true
        /// What came of it while the connection stays open.
        func begin(_ text: String, in pieces: Int, _ expectations: ResponseReader.Expectations) -> (code: TransferErrorCode?, body: [UInt8]) {
            var reader = ResponseReader(), buffer = ByteBuffer(capacity: 64), recorder = Recorder(), info = TransferInfo()
            reader.reset(expectations)
            do throws(TransferError) {
                for piece in Array(text.utf8).chunks(pieces) {
                    buffer.append(copying: piece.span.bytes)
                    try reader.process(&buffer, handler: &recorder, info: &info)
                }
            } catch { return (error.code, recorder.body) }
            return (nil, recorder.body)
        }
        for text in ["X", "HELLO", "HTTQ", "\r\n", "SSH-2.0-x\r\n", " HTTP/1.1"] {
            for pieces in [1, 100] {
                #expect(begin(text, in: pieces, .init()).code == .unsupportedProtocol, "\(text.debugDescription)")
                let taken = begin(text, in: pieces, any)
                #expect(taken.code == nil && taken.body == Array(text.utf8), "\(text.debugDescription)")
            }
        }
        for text in ["H", "HTTP", "HTTP/", "HTTP/1.1 2"] {
            for expectations in [.init(), any] {
                let waiting = begin(text, in: 1, expectations)
                #expect(waiting.code == nil && waiting.body.isEmpty, "\(text)")
                // Cut there, it's no answer, of any kind.
                #expect(read(text, expectations).code == .gotNothing, "\(text)")
            }
        }
        #expect(read("HELLO", any).body == Array("HELLO".utf8))
    }

    @Test func headsHaveALimit() {
        let endless = [UInt8]("HTTP/1.1 200 OK\r\n".utf8) + Array(repeating: [UInt8]("X: \(String(repeating: "y", count: 90))\r\n".utf8), count: 4000).flatMap(\.self)
        #expect(read(endless, piece: 4096).code == .receiveError)
    }
}

private extension [UInt8] {
    func chunks(_ count: Int) -> [[UInt8]] { stride(from: 0, to: self.count, by: count).map { Array(self[$0..<Swift.min($0 + count, self.count)]) } }
}

/// Several responses through one reader, as a connection's come.
@Suite struct ConsecutiveResponseTests {
    /// "hello, hello, hello\n", by gzip.
    private static let gzip: [UInt8] = [
        0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0x03, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0xD7, 0x51, 0xC8, 0x40, 0xA2, 0xB8, 0, 0xE7, 0x42, 0x6E, 0x52, 0x14, 0, 0, 0,
    ]

    private static func response(_ body: [UInt8]) -> [UInt8] {
        Array("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
    }

    private func read(_ response: [UInt8], _ reader: inout ResponseReader, limit: Int = .max) -> (body: [UInt8], code: TransferErrorCode?) {
        var expectations = ResponseReader.Expectations(), buffer = ByteBuffer(capacity: 1024), recorder = Recorder(), info = TransferInfo()
        expectations.decodes = .content
        expectations.maximumBodyByteCount = limit
        reader.reset(expectations)
        buffer.append(copying: response.span.bytes)
        do throws(TransferError) { try reader.process(&buffer, handler: &recorder, info: &info) } catch { return (recorder.body, error.code) }
        return (recorder.body, nil)
    }

    /// What a response that failed had decoded so far must not start the next one's body.
    @Test func aFailedBodyLeavesNothingBehind() {
        var reader = ResponseReader()
        var damaged = Self.gzip
        damaged[damaged.count - 6] ^= 0xFF
        #expect(read(Self.response(damaged), &reader).code == .badContentEncoding)
        let whole = read(Self.response(Self.gzip), &reader)
        #expect(whole.body == Array("hello, hello, hello\n".utf8) && whole.code == nil)
    }

    /// The limit is on what a body decodes to.
    @Test func aLimitOnWhatIsWritten() {
        var reader = ResponseReader()
        let cut = read(Self.response(Self.gzip), &reader, limit: 19)
        #expect(cut.code == .fileSizeExceeded)
        #expect(read(Self.response(Self.gzip), &reader, limit: 100).code == nil)
    }
}
