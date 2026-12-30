import Bytes
import BytesCrypto
import BytesTestSupport
import FuzzCore
import HTTP1
import HTTP2
import HTTP3
import HTTPBytes
import WebSocket

/// What comes from a network. The first byte says how the rest is cut up: what's found is the same in one piece and in small ones.
enum ProtocolTargets {
    static let targets: [FuzzTarget] = [
        make("x509", certificateSeeds, certificate), make("pem", pemSeeds, pem),
        make("http1-request", requestSeeds, dictionary: http1Words) { pieces($0, request) }, make("http1-response", responseSeeds, dictionary: http1Words) { pieces($0, response) },
        make("http1-chunked", chunkedSeeds, dictionary: ["0\r\n\r\n", "\r\n", ";a=b", "FFFFFFFFFFFFFFFF"], chunked),
        make("hpack", hpackSeeds, hpack), make("qpack", qpackSeeds, qpack),
        make("http2-frames", http2Seeds) { pieces($0, http2Frames) }, make("http3-frames", http3Seeds) { pieces($0, http3Frames) },
        make("websocket", webSocketSeeds, webSocket),
    ]

    private static let http1Words = ["\r\n", "\r\n\r\n", " HTTP/1.1", "Content-Length: ", "Transfer-Encoding: chunked", ": ", "\n", "\t"]

    private static func make(
        _ name: String, _ seeds: @escaping @Sendable () -> [[UInt8]], dictionary: [String] = [], _ body: @escaping @Sendable (RawSpan) -> FuzzOutcome
    ) -> FuzzTarget {
        var target = FuzzTarget(name, seeds: seeds) { _ in { input in CodecBody.withCopy(input, body) } }
        target.maximumInputByteCount = 8 << 10
        target.dictionary = dictionary.map { Array($0.utf8) }
        return target
    }

    /// What a parser found, in a form that can be compared: its events' bytes, one after the other, and whether it gave up.
    struct Found: Equatable {
        var events: [UInt8] = []
        var isRefused = false
        /// The bytes used, or a head's.
        var used = 0

        mutating func add(_ kind: UInt8, _ bytes: borrowing RawSpan) {
            events.append(kind)
            withUnsafeBytes(of: UInt32(bytes.byteCount)) { events.append(contentsOf: $0) }
            bytes.withUnsafeBytes { events.append(contentsOf: $0) }
        }

        mutating func add(_ kind: UInt8, _ values: UInt64...) {
            events.append(kind)
            for value in values { withUnsafeBytes(of: value) { events.append(contentsOf: $0) } }
        }
    }

    /// `parse` of the bytes after the first: at once, and with ever more of them, by the first byte's steps.
    private static func pieces(_ input: RawSpan, _ parse: (RawSpan, _ step: Int) -> Found) -> FuzzOutcome {
        guard input.byteCount > 1 else { return .fine(outputByteCount: 0) }
        let step = 1 + Int(input.unsafeLoad(fromByteOffset: 0, as: UInt8.self) & 63), bytes = input.extracting(1...)
        let whole = parse(bytes, bytes.byteCount), stepped = parse(bytes, step)
        if whole != stepped { return .wrong("at once: \(whole.isRefused ? "refused" : "read"), in steps: \(stepped.isRefused ? "refused" : "read"), or other events") }
        return .fine(outputByteCount: whole.events.count * 4)
    }

    // MARK: Certificates

    @Sendable private static func certificate(_ der: RawSpan) -> FuzzOutcome {
        var total = 0
        if let certificate = try? X509Certificate(derEncoded: der) {
            var extensions = certificate.extensions
            while let next = extensions.next() { total += next.identifier.description.utf8.count + next.value.byteCount }
            for name in [0, 1] {
                var attributes = name == 0 ? certificate.issuer.attributes : certificate.subject.attributes
                while let next = attributes.next() { total += next.type.description.utf8.count + (next.string?.utf8.count ?? 0) }
            }
            if var usages = certificate.extendedKeyUsage { while let usage = usages.next() { total += usage.description.utf8.count } }
            total += certificate.tbsCertificate.byteCount + certificate.signature.byteCount + certificate.publicKey.byteCount + certificate.subjectPublicKeyInfo.byteCount
            total += "\(certificate.signatureAlgorithm)\(certificate.notBefore)\(certificate.notAfter)\(String(describing: certificate.namedCurve))".utf8.count
        }
        if (try? X509RevocationList(derEncoded: der)) != nil { total += 1 }
        if (try? OCSPResponse(derEncoded: der)) != nil { total += 1 }
        return .fine(outputByteCount: total)
    }

    @Sendable private static func pem(_ text: RawSpan) -> FuzzOutcome {
        guard let documents = try? PEM.decodeAll(text, label: "CERTIFICATE") else { return .fine(outputByteCount: 0) }
        let again = try? PEM.decodeAll(documents.map { PEM.encode($0.span.bytes, label: "CERTIFICATE") }.joined(), label: "CERTIFICATE")
        return again == documents ? .fine(outputByteCount: text.byteCount * 2) : .wrong("written and read, the documents are others")
    }

    // MARK: HTTP/1

    private static func request(_ bytes: RawSpan, step: Int) -> Found {
        var parser = HTTP1RequestParser(), found = Found(), given = min(step, bytes.byteCount)
        do throws(HTTP1Error) {
            while true {
                switch try parser.next(in: bytes.extracting(0..<given)) {
                case let .requestLine(line):
                    found.add(1, line.method)
                    found.add(2, line.target)
                case let .field(field):
                    found.add(3, field.name)
                    found.add(4, field.value)
                case let .end(count):
                    found.used = count
                    return found
                case .needsMore:
                    if given == bytes.byteCount { return found }
                    given = min(bytes.byteCount, given + step)
                }
            }
        } catch {
            found.isRefused = true
            return found
        }
    }

    private static func response(_ bytes: RawSpan, step: Int) -> Found {
        var parser = HTTP1ResponseParser(), found = Found(), given = min(step, bytes.byteCount)
        do throws(HTTP1Error) {
            while true {
                switch try parser.next(in: bytes.extracting(0..<given)) {
                case let .statusLine(line): found.add(1, line.reasonPhrase)
                case let .field(field):
                    found.add(3, field.name)
                    found.add(4, field.value)
                case let .end(count):
                    found.used = count
                    return found
                case .needsMore:
                    if given == bytes.byteCount { return found }
                    given = min(bytes.byteCount, given + step)
                }
            }
        } catch {
            found.isRefused = true
            return found
        }
    }

    @Sendable private static func chunked(_ input: RawSpan) -> FuzzOutcome {
        pieces(input) { bytes, step in
            var decoder = HTTP1ChunkedDecoder(), found = Found(), body: [UInt8] = [], given = min(step, bytes.byteCount), at = 0
            do throws(HTTP1Error) {
                loop: while true {
                    var used = 0
                    let event = try decoder.next(in: bytes.extracting(at..<given), consumed: &used)
                    guard used >= 0, used <= given - at else { fatalError("used \(used) bytes of \(given - at)") }
                    at += used
                    switch event {
                    case let .data(data): data.withUnsafeBytes { body.append(contentsOf: $0) }
                    case let .trailer(field):
                        found.add(3, field.name)
                        found.add(4, field.value)
                    case .end:
                        found.used = at
                        break loop
                    case .needsMore:
                        if given == bytes.byteCount { break loop }
                        given = min(bytes.byteCount, given + step)
                    }
                }
            } catch { found.isRefused = true }
            found.add(5, body.span.bytes)
            return found
        }
    }

    // MARK: Fields

    /// Blocks, each behind its length in one byte (all that's left, if that's less), for one decoder: its fields one by one, and all into a store, must be the same.
    @Sendable private static func hpack(_ input: RawSpan) -> FuzzOutcome {
        var one = HPACKDecoder(maximumTableSize: 512), all = HPACKDecoder(maximumTableSize: 512), at = 0, total = 0
        var store = HTTPFieldStore()
        while at < input.byteCount {
            let count = min(Int(input.unsafeLoad(fromByteOffset: at, as: UInt8.self)), input.byteCount - at - 1)
            let block = input.extracting(at + 1..<at + 1 + count)
            at += 1 + count
            var single = Found(), stored = Found()
            do throws(HPACKError) {
                while let field = try one.next(in: block) {
                    single.add(1, field.name)
                    single.add(2, field.value)
                }
            } catch { single.isRefused = true }
            store.clear()
            // (A store takes no malformed fields, but a decoder goes on after them.)
            var isMalformed = false
            do throws(HPACKError) { try all.decode(block, into: &store) } catch {
                isMalformed = error == .malformedField
                stored.isRefused = !isMalformed
            }
            if single.isRefused != stored.isRefused { return .wrong("one by one refused: \(single.isRefused), into a store: \(stored.isRefused)") }
            if single.isRefused { break }
            for index in 0..<store.count {
                let field = store.field(at: index)
                stored.add(1, field.name)
                stored.add(2, field.value)
            }
            if isMalformed ? !single.events.starts(with: stored.events) : single != stored { return .wrong("other fields one by one than into a store") }
            if one.tableSize != all.tableSize || one.tableSize > one.tableMaximumSize { return .wrong("the tables' sizes are \(one.tableSize) and \(all.tableSize)") }
            total += single.events.count
        }
        return .fine(outputByteCount: total * 4)
    }

    /// The encoder's stream, behind its length in two bytes, then a section: with the stream at once, and byte by byte.
    @Sendable private static func qpack(_ input: RawSpan) -> FuzzOutcome {
        guard input.byteCount > 2 else { return .fine(outputByteCount: 0) }
        let count = min(Int(input.unsafeLoadUnaligned(fromByteOffset: 0, as: UInt16.self)), input.byteCount - 2)
        let stream = input.extracting(2..<2 + count), section = input.extracting((2 + count)...)
        var found: [Found] = []
        for step in [max(1, count), 1] {
            var decoder = QPACKDecoder(maximumTableCapacity: 1024), result = Found(), at = 0, given = 0
            do throws(QPACKError) {
                while given < count {
                    given = min(count, given + step)
                    at += try decoder.processEncoderStream(stream.extracting(at..<given))
                }
                result.add(9, UInt64(decoder.insertCount), UInt64(decoder.tableSize), UInt64(at))
                var fields = HTTPFieldStore()
                if try decoder.decode(section, stream: 4, into: &fields) {
                    for index in 0..<fields.count {
                        let field = fields.field(at: index)
                        result.add(1, field.name)
                        result.add(2, field.value)
                    }
                } else {
                    result.add(8)
                }
            } catch { result.isRefused = true }
            found.append(result)
        }
        if found[0] != found[1] { return .wrong("the stream at once and byte by byte aren't the same") }
        return .fine(outputByteCount: found[0].events.count * 4)
    }

    // MARK: Frames

    private static func http2Frames(_ bytes: RawSpan, step: Int) -> Found {
        var parser = HTTP2FrameParser(), found = Found(), given = min(step, bytes.byteCount), at = 0
        do throws(HTTP2Error) {
            while true {
                var used = 0
                let frame = try parser.next(in: bytes.extracting(at..<given), consumed: &used)
                guard used >= 0, used <= given - at else { fatalError("used \(used) bytes of \(given - at)") }
                at += used
                switch frame {
                case let .data(stream, payload, end, count):
                    found.add(1, UInt64(stream.rawValue), end ? 1 : 0, UInt64(count))
                    found.add(1, payload)
                case let .headers(stream, block, end, isLast, _):
                    found.add(2, UInt64(stream.rawValue), end ? 1 : 0, isLast ? 1 : 0)
                    found.add(2, block)
                case let .rejectedHeaders(_, block, _, _): found.add(3, block)
                case .priority: found.add(4)
                case let .resetStream(stream, code): found.add(5, UInt64(stream.rawValue), UInt64(code.rawValue))
                case let .settings(settings): found.add(6, settings.entries)
                case let .pushPromise(_, promised, block, _):
                    found.add(7, UInt64(promised.rawValue))
                    found.add(7, block)
                case let .ping(_, data): found.add(8, data)
                case let .goaway(_, _, data): found.add(9, data)
                case let .windowUpdate(_, increment): found.add(10, UInt64(increment))
                case let .continuation(_, block, _): found.add(11, block)
                case let .priorityUpdate(_, value): found.add(12, value)
                case let .unknown(_, _, _, payload): found.add(13, payload)
                case .needsMore:
                    if given == bytes.byteCount {
                        found.used = at
                        return found
                    }
                    given = min(bytes.byteCount, given + step)
                }
            }
        } catch {
            found.isRefused = true
            return found
        }
    }

    /// (DATA and frames that aren't known come in parts, as many as there are pieces: their bytes are put together.)
    private static func http3Frames(_ bytes: RawSpan, step: Int) -> Found {
        var parser = HTTP3FrameParser(streamKind: .request), found = Found(), body: [UInt8] = [], given = min(step, bytes.byteCount), at = 0
        do throws(HTTP3Error) {
            loop: while true {
                var used = 0
                let frame = try parser.next(in: bytes.extracting(at..<given), consumed: &used)
                guard used >= 0, used <= given - at else { fatalError("used \(used) bytes of \(given - at)") }
                at += used
                switch frame {
                case let .data(payload): payload.withUnsafeBytes { body.append(contentsOf: $0) }
                case let .headers(section): found.add(2, section)
                case let .cancelPush(id): found.add(3, id)
                case let .settings(settings): found.add(4, settings.bytes)
                case let .pushPromise(id, section):
                    found.add(5, id)
                    found.add(5, section)
                case let .goaway(id): found.add(6, id)
                case let .maxPushID(id): found.add(7, id)
                case let .priorityUpdate(_, id, value):
                    found.add(8, id)
                    found.add(8, value)
                case let .unknown(_, payload, _): payload.withUnsafeBytes { body.append(contentsOf: $0) }
                case .needsMore:
                    if given == bytes.byteCount { break loop }
                    given = min(bytes.byteCount, given + step)
                }
            }
            found.used = at
        } catch { found.isRefused = true }
        found.add(1, body.span.bytes)
        return found
    }

    /// The first byte: the side, and whether compressed messages may come; the second: the steps.
    @Sendable private static func webSocket(_ input: RawSpan) -> FuzzOutcome {
        guard input.byteCount > 2 else { return .fine(outputByteCount: 0) }
        let flags = input.unsafeLoad(fromByteOffset: 0, as: UInt8.self), step = 1 + Int(input.unsafeLoad(fromByteOffset: 1, as: UInt8.self) & 63)
        let bytes = input.extracting(2...)
        let whole = webSocket(bytes, flags, step: bytes.byteCount), stepped = webSocket(bytes, flags, step: step)
        if whole != stepped { return .wrong("at once: \(whole.isRefused ? "refused" : "read"), in steps: \(stepped.isRefused ? "refused" : "read"), or other messages") }
        return .fine(outputByteCount: whole.events.count * 4)
    }

    private static func webSocket(_ bytes: RawSpan, _ flags: UInt8, step: Int) -> Found {
        var options = WebSocketOptions()
        options.maximumMessageByteCount = 1 << 16
        options.allowsCompressedMessages = flags & 2 != 0
        let isServer = flags & 1 != 0
        var connection = WebSocketConnection(role: isServer ? .server : .client, options: options), found = Found(), message: [UInt8] = [], at = 0
        do throws(WebSocketError) {
            while at < bytes.byteCount {
                // (A server unmasks in place.)
                var piece = bytes.extracting(at..<min(bytes.byteCount, at + step)).withUnsafeBytes { Array($0) }
                at += piece.count
                var span = piece.mutableSpan
                var mutable = span.mutableBytes
                var isDone = false
                if isServer {
                    while !isDone { isDone = try add(connection.next(in: &mutable), &found, &message) }
                } else {
                    var readable = mutable.bytes
                    while !isDone { isDone = try add(connection.next(in: &readable), &found, &message) }
                }
                if connection.isClosed { break }
            }
        } catch { found.isRefused = true }
        return found
    }

    /// Whether `event` is the last of these bytes.
    private static func add(_ event: borrowing WebSocketEvent, _ found: inout Found, _ message: inout [UInt8]) -> Bool {
        switch event {
        case let .message(part):
            part.bytes.withUnsafeBytes { message.append(contentsOf: $0) }
            if part.isLast {
                found.add(part.kind == .text ? 1 : 2, message.span.bytes)
                message = []
            }
        case .ping: found.add(3)
        case .pong: found.add(4)
        case let .close(code):
            found.add(5, UInt64(code?.rawValue ?? 0))
            return true
        case .needsMore: return true
        }
        return false
    }

    // MARK: Seeds

    @Sendable private static func certificateSeeds() -> [[UInt8]] {
        pemSeeds().flatMap { (try? PEM.decodeAll($0.span.bytes, label: "CERTIFICATE")) ?? [] }.filter { $0.count < 4000 }
    }

    @Sendable private static func pemSeeds() -> [[UInt8]] { Codecs.files(["tls-certificates"], [".pem"], most: 6000, count: 40).map(\.bytes) }

    @Sendable private static func requestSeeds() -> [[UInt8]] {
        ["GET / HTTP/1.1\r\nHost: a.example\r\nAccept: */*\r\n\r\n", "\r\nPOST /a?b=c%20d HTTP/1.0\r\nContent-Length: 3\r\nX:  y \t\r\nEmpty:\r\n\r\nabc", "OPTIONS * HTTP/1.1\r\nTransfer-Encoding: chunked\r\nCookie: \(String(repeating: "k=v; ", count: 30))\r\n\r\n"].map { Array(("\u{5}" + $0).utf8) }
    }

    @Sendable private static func responseSeeds() -> [[UInt8]] {
        ["HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nDate: Tue, 29 Dec 2026 10:00:00 GMT\r\n\r\n<p>", "HTTP/1.1 304 \r\nETag: \"\(String(repeating: "x", count: 70))\"\r\n\r\n", "HTTP/1.0 404 Not Found Here\r\n\r\n"].map { Array(("\u{7}" + $0).utf8) }
    }

    @Sendable private static func chunkedSeeds() -> [[UInt8]] {
        ["5\r\nhello\r\n1a;name=\"v\"\r\nabcdefghijklmnopqrstuvwxyz\r\n0\r\n\r\n", "0\r\nTrailer: x\r\nOther: y\r\n\r\nrest", "000A\r\n0123456789\r\n0\r\n\r\n"].map { Array(("\u{3}" + $0).utf8) }
    }

    private static func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex.utf8).compactMap { Character(UnicodeScalar($0)).hexDigitValue }
        return stride(from: 0, to: digits.count - 1, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
    }

    /// RFC 7541's examples (appendix C), one after the other.
    @Sendable private static func hpackSeeds() -> [[UInt8]] {
        let plain = ["828684410f7777772e6578616d706c652e636f6d", "828684be58086e6f2d6361636865", "828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565"]
        let huffman = ["828684418cf1e3c2e5f23a6ba0ab90f4ff", "828684be5886a8eb10649cbf", "828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf"]
        let other = ["400a637573746f6d2d6b65790d637573746f6d2d686561646572", "040c2f73616d706c652f70617468", "100870617373776f726406736563726574", "3fe101", "203fe10182"]
        return [plain, huffman, other].map { blocks in blocks.flatMap { [UInt8($0.utf8.count / 2)] + bytes($0) } } + (plain + huffman + other).map { [UInt8($0.utf8.count / 2)] + bytes($0) }
    }

    /// RFC 9204's examples (appendix B).
    @Sendable private static func qpackSeeds() -> [[UInt8]] {
        let stream = "3fbd01c00f7777772e6578616d706c652e636f6dc10c2f73616d706c652f70617468", more = stream + "4a637573746f6d2d6b65790c637573746f6d2d76616c7565" + "02"
        return [("", "0000510b2f696e6465782e68746d6c"), (stream, "03811011"), (more, "050080c181"), (more + "810d637573746f6d2d76616c756532", "050080c181"), (stream, "0000d1d7")].map { stream, section in
            let stream = bytes(stream)
            return [UInt8(stream.count & 0xFF), UInt8(stream.count >> 8)] + stream + bytes(section)
        }
    }

    @Sendable private static func http2Seeds() -> [[UInt8]] {
        func frame(_ type: UInt8, _ flags: UInt8, _ stream: UInt8, _ payload: [UInt8]) -> [UInt8] { [0, 0, UInt8(payload.count), type, flags, 0, 0, 0, stream] + payload }
        let settings = frame(4, 0, 0, [0, 3, 0, 0, 0, 100, 0, 4, 0, 1, 0, 0]) + frame(4, 1, 0, [])
        let headers = frame(1, 4, 1, [0x82, 0x86]) + frame(0, 9, 1, [2, 1, 2, 3, 0, 0]), padded = frame(1, 0x28, 3, [1, 0, 0, 0, 0, 15, 0x82, 0]) + frame(9, 4, 3, [0x86])
        let others = frame(6, 0, 0, Array(1...8)) + frame(3, 0, 1, [0, 0, 0, 8]) + frame(8, 0, 0, [0, 0, 1, 0]) + frame(7, 0, 0, Array(repeating: 0, count: 8) + [1, 2]) + frame(2, 0, 5, [0, 0, 0, 1, 7])
        let rare = frame(5, 4, 1, [0, 0, 0, 2, 0x82]) + frame(16, 0, 0, [0, 0, 0, 1] + Array("u=1".utf8)) + frame(77, 0, 0, [1, 2, 3])
        return [settings, headers, padded, others, rare, settings + headers + others].map { [4] + $0 }
    }

    @Sendable private static func http3Seeds() -> [[UInt8]] {
        let headers: [UInt8] = [1, 4, 0, 0, 0xD1, 0xD7], data: [UInt8] = [0, 5, 1, 2, 3, 4, 5], unknown: [UInt8] = [0x40, 0x5F, 3, 9, 9, 9], push: [UInt8] = [5, 4, 1, 0, 0, 0xD1]
        return [headers + data + headers, unknown + headers + unknown + data + data, push + headers, headers + [0, 0x40, 70] + Array(repeating: 7, count: 70)].map { [2] + $0 }
    }

    @Sendable private static func webSocketSeeds() -> [[UInt8]] {
        func masked(_ first: UInt8, _ payload: [UInt8]) -> [UInt8] {
            let key: [UInt8] = [1, 2, 3, 4], length: [UInt8] = payload.count < 126 ? [0x80 | UInt8(payload.count)] : [0xFE, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
            return [first] + length + key + payload.enumerated().map { $1 ^ key[$0 & 3] }
        }
        let text = Array("h\u{E9}llo \u{1F600}".utf8)
        let server: [[UInt8]] = [
            masked(0x81, text), masked(1, Array(text.prefix(2))) + masked(0x89, [1, 2]) + masked(0x80, Array(text.dropFirst(2))), masked(0x82, Array(repeating: 5, count: 200)), masked(0x88, [3, 0xE8, 98, 121, 101]),
            masked(0xC1, [1, 2, 3]) + masked(0x8A, []),
        ]
        let client: [[UInt8]] = [[0x81, UInt8(text.count)] + text, [1, 2] + text.prefix(2) + [0x89, 0, 0x80, UInt8(text.count - 2)] + text.dropFirst(2), [0x82, 126, 0, 130] + Array(repeating: 6, count: 130), [0x88, 2, 3, 0xE9]]
        return server.map { [3, 4] + $0 } + client.map { [2, 6] + $0 }
    }
}
