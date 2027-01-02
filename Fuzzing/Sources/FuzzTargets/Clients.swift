import Bytes
import BytesFuzzing
import FuzzCore
import HTTP2
import HTTP3
import HTTPBytes
import SwurlFuzzing
import WebSocket
import WebSocketDeflate

/// What a client gets from a server that it doesn't trust: whole connections, with what an application does between the server's bytes, and the values of fields. Each is asked
/// twice, in one piece and in several or read and read again, and has to say the same. TLS, QUIC, and swurl's own readers are beside their code (BytesFuzzing, SwurlFuzzing).
enum ClientTargets {
    static let targets: [FuzzTarget] = [
        other("quic-frames", { FuzzedQUIC.frameSeeds }, FuzzedQUIC.frames), other("quic-datagrams", { FuzzedQUIC.datagramSeeds }, FuzzedQUIC.datagrams),
        other("quic-handshake", { FuzzedQUIC.handshakeSeeds }, FuzzedQUIC.handshake),
        other("tls13-server", { FuzzedTLS.seeds13 }, FuzzedTLS.server13), other("tls12-server", { FuzzedTLS.seeds12 }, FuzzedTLS.server12),
        make("url", urlSeeds, dictionary: ["http://", "https:", "//", "/../", "%2e", "%00", "[::1]", "@", ":80", "?", "#", "xn--"], url),
        make("structured-fields", fieldSeeds, dictionary: [";a=", ", ", "(", ")", ":aGk=:", "%\"", "?1", "@1", "\\\""], structuredFields),
        make("http2-client", http2Seeds, http2), make("http3-client", http3Seeds, http3), make("websocket-deflate", deflateSeeds, deflate),
        other("cookies", { FuzzedText.cookieSeeds }, dictionary: ["; Domain=", "; Path=/", "; Secure", "; Max-Age=", "; Expires=", "__Host-", "__Secure-", "#HttpOnly_", "\tTRUE\t", "\tFALSE\t", "example.com", "\n"], FuzzedText.cookies),
        other("hsts-altsvc", { FuzzedText.hostListSeeds }, dictionary: ["max-age=", "includeSubDomains", "h3=\"", "; ma=", "; persist=1", "clear", "unlimited", "www.example.com", " \"20301231 10:00:00\"", "\n"], FuzzedText.hostLists),
        other("dns-answer", { FuzzedText.nameAnswerSeeds }, FuzzedText.nameAnswer),
        other("netrc", { FuzzedText.netrcSeeds }, dictionary: ["machine ", "default", "login ", "password ", "account ", "macdef ", "www.example.com", "\"", "\\", "\n"], FuzzedText.netrc),
        other("config-file", { FuzzedText.configFileSeeds }, dictionary: ["\"", "\\", "=", ":", "#", "--", "\r\n"], FuzzedText.configFile),
    ]

    private static func make(
        _ name: String, _ seeds: @escaping @Sendable () -> [[UInt8]], dictionary: [String] = [], _ body: @escaping @Sendable (RawSpan) -> FuzzOutcome
    ) -> FuzzTarget {
        var target = FuzzTarget(name, seeds: seeds) { _ in { input in CodecBody.withCopy(input, body) } }
        target.maximumInputByteCount = 4 << 10
        target.dictionary = dictionary.map { Array($0.utf8) }
        return target
    }

    /// One that's beside its code, and says what's wrong, if something is.
    private static func other(
        _ name: String, _ seeds: @escaping @Sendable () -> [[UInt8]], dictionary: [String] = [], _ body: @escaping @Sendable (RawSpan) -> String?
    ) -> FuzzTarget {
        make(name, seeds, dictionary: dictionary) { input in body(input).map { .wrong($0) } ?? .fine(outputByteCount: 1 << 16) }
    }

    // MARK: URLs

    /// The first byte has the options. What's kept of a URL is as a URL should be: read again, it's the same, with the same parts.
    @Sendable private static func url(_ input: RawSpan) -> FuzzOutcome {
        guard input.byteCount > 1, let base = try? HTTPURL("https://user:pw@example.com:8443/a/b/c?x=1#frag") else { return .fine(outputByteCount: 0) }
        let options = HTTPURL.Options(rawValue: input.byte(at: 0) & 15), text = input.extracting(1...)
        // As it's typed, then as a `Location` from two places, each of which is a URL again.
        let typed = try? HTTPURL(parsing: text, options: options), places = [typed, try? base.resolving(text, options: options), typed.flatMap { try? $0.resolving(text, options: options) }]
        for case let found? in places {
            guard let again = try? HTTPURL(parsing: found.bytes, options: options) else { return .wrong("a URL that was read isn't one when it's read again") }
            if !again.bytes.bytesEqual(found.bytes) { return .wrong("read again, a URL is another") }
            if parts(again) != parts(found) { return .wrong("read again, a URL has other parts") }
        }
        return .fine(outputByteCount: 1 << 12)
    }

    private static func parts(_ url: HTTPURL) -> [[UInt8]] {
        func bytes(_ part: RawSpan?) -> [UInt8] { if let part { [1] + [UInt8](copying: part) } else { [] } }
        return [bytes(url.host), bytes(url.path), bytes(url.user), bytes(url.query), bytes(url.requestTarget), Array("\(url.port) \(url)".utf8)]
    }

    // MARK: Structured Fields

    /// One value of each kind. What can be read can be written, and that, read and written again, is the same.
    @Sendable private static func structuredFields(_ input: RawSpan) -> FuzzOutcome {
        for kind in ["an item", "a list", "a dictionary"] {
            guard let first = written(input, as: kind) else { continue }
            guard let text = first.text else { return .wrong("\(kind) that was read can't be written") }
            guard let second = written(text.span.bytes, as: kind)?.text else { return .wrong("\(kind) that was written can't be read") }
            if first.text != second { return .wrong("\(kind), written, read, and written again, is another") }
        }
        return .fine(outputByteCount: 1 << 16)
    }

    private struct Written { var text: [UInt8]? }

    /// The field's value as it's written; `nil` if it can't be read, without text if it can't be written.
    private static func written(_ field: RawSpan, as kind: String) -> Written? {
        var item: HTTPStructuredItem?, list = HTTPStructuredList(field), dictionary = HTTPStructuredDictionary(field)
        switch kind {
        case "an item":
            guard let found = try? HTTPStructuredItem(parsing: field) else { return nil }
            item = found
        case "a list": do { while try list.next() != nil {} } catch { return nil }
        default: do { while try dictionary.next() != nil {} } catch { return nil }
        }
        var output = [UInt8](repeating: 0, count: 2 * field.byteCount + 64), count = 0
        do throws(HTTPStructuredFieldError) {
            var span = output.mutableSpan, writer = AlignedBytesWriter(&span)
            if let item { try HTTPStructuredFieldEncoder.write(item, to: &writer) }
            if kind == "a list" { try HTTPStructuredFieldEncoder.writeList(HTTPStructuredList(field), to: &writer) }
            if kind == "a dictionary" { try HTTPStructuredFieldEncoder.writeDictionary(HTTPStructuredDictionary(field), to: &writer) }
            count = writer.byteCount
        } catch { return Written(text: nil) }
        return Written(text: Array(output.prefix(count)))
    }

    // MARK: HTTP/2 and HTTP/3

    /// What a client was told, in order. A body's bytes come in as many parts as there are pieces: they count where something else follows.
    private struct Told {
        private(set) var events = ProtocolTargets.Found(), withBodies = ProtocolTargets.Found()
        private var bodies: [UInt64: [UInt8]] = [:]
        var sent: [UInt8] = []
        var hasFailed = false

        mutating func add(_ kind: UInt8, _ stream: UInt64, _ number: Int = 0) {
            finish(stream)
            events.add(kind, stream, UInt64(bitPattern: Int64(number)))
            withBodies.add(kind, stream, UInt64(bitPattern: Int64(number)))
        }

        mutating func add(_ kind: UInt8, _ text: RawSpan) {
            events.add(kind, text)
            withBodies.add(kind, text)
        }

        mutating func add(_ stream: UInt64, body: RawSpan) { bodies[stream, default: []] += [UInt8](copying: body) }

        mutating func finish(_ stream: UInt64) { if let body = bodies.removeValue(forKey: stream) { withBodies.add(0, body.span.bytes) } }

        mutating func finish() { for stream in bodies.keys.sorted() { finish(stream) } }

        /// What's wrong with the same in pieces. (An error ends what came at once before all of a body is told of; what came before that is the same.)
        func difference(_ pieces: Told) -> String? {
            if hasFailed != pieces.hasFailed { return "at once: \(hasFailed ? "failed" : "fine"), in pieces: \(pieces.hasFailed ? "failed" : "fine")" }
            if events != pieces.events { return "other events in pieces than at once" }
            if hasFailed { return nil }
            if withBodies != pieces.withBodies { return "other bodies in pieces than at once" }
            return sent == pieces.sent ? nil : "other bytes sent for pieces than at once"
        }
    }

    /// Both readings of an input, `run` with the size of its pieces.
    private static func twice(_ input: RawSpan, _ run: (_ bytes: [UInt8], _ flags: UInt8, _ step: Int) -> Told) -> FuzzOutcome {
        guard input.byteCount > 2 else { return .fine(outputByteCount: 0) }
        let bytes = [UInt8](copying: input.extracting(2...)), flags = input.byte(at: 0)
        let whole = run(bytes, flags, .max / 2), pieces = run(bytes, flags, 1 + Int(input.byte(at: 1) & 63))
        return whole.difference(pieces).map { .wrong($0) } ?? .fine(outputByteCount: 1 << 16)
    }

    /// The first byte: the client's options; the second: the steps. Then, over and over, a byte that's the application's turn from 0xF9 on, or else says how many of the
    /// server's bytes follow.
    @Sendable private static func http2(_ input: RawSpan) -> FuzzOutcome {
        twice(input) { bytes, flags, step in
            var options = HTTP2ClientOptions(), told = Told()
            options.maximumHeaderListSize = flags & 1 != 0 ? 300 : 300 << 10
            options.headerTableSize = flags & 2 != 0 ? 4096 : 0
            options.opensWindowsOnArrival = flags & 4 == 0
            if flags & 8 != 0 { options.streamWindowSize = 100 }
            var connection = HTTP2ClientConnection(options: options), streams: [HTTP2StreamID] = [], waiting: [UInt8] = [], position = 0
            func open(_ method: String) {
                if let id = try? connection.openStream(method: method, scheme: "https", authority: "example.com", path: "/", fields: HTTPFieldStore(), endStream: method != "POST") { streams.append(id) }
            }
            func send() {
                while connection.hasOutput {
                    var count = 0
                    for index in 0..<connection.segmentCount {
                        let segment = connection.segment(at: index)
                        // (Where the caller opens the windows, he does so for each part of a body that comes.)
                        if options.opensWindowsOnArrival { told.sent += [UInt8](copying: segment.bytes) + [UInt8](repeating: 0, count: segment.bodyByteCount) }
                        count += segment.bytes.byteCount + segment.bodyByteCount
                    }
                    connection.didSend(count)
                }
            }
            for method in ["GET", "HEAD", "POST"] { open(method) }
            reading: while position < bytes.count {
                let turn = bytes[position]
                position += 1
                switch turn {
                case 0xFF: connection.releaseMemory()
                case 0xFC..<0xFF: connection.cancel(streams[Int(turn) - 0xFC])
                case 0xFB: _ = connection.sendData(byteCount: 1000, endStream: false, on: streams[2])
                case 0xFA: open("GET")
                case 0xF9: send()
                default:
                    let end = min(position + 1 + Int(turn), bytes.count)
                    while position < end {
                        let given = min(position + step, end)
                        waiting += bytes[position..<given]
                        position = given
                        do throws(HTTP2Error) { try take(&waiting, &connection, options, &told) } catch {
                            told.hasFailed = true
                            break reading
                        }
                    }
                }
            }
            told.finish()
            send()
            return told
        }
    }

    /// Takes what there is of the server's bytes.
    private static func take(_ waiting: inout [UInt8], _ connection: inout HTTP2ClientConnection, _ options: HTTP2ClientOptions, _ told: inout Told) throws(HTTP2Error) {
        var at = 0, isDone = false
        while !isDone {
            var used = 0, taken: (stream: HTTP2StreamID, count: Int)?
            switch try connection.next(in: waiting.span.bytes.extracting(at...), consumed: &used) {
            case let .head(stream, status): told.add(1, UInt64(stream.rawValue), Int(status.code))
            case let .field(stream, field):
                told.add(2, UInt64(stream.rawValue))
                told.add(3, field.name)
                told.add(4, field.value)
            case let .headEnd(stream, head): told.add(5, UInt64(stream.rawValue), (head.contentLength ?? -1) * 2 + (head.endsStream ? 1 : 0))
            case let .data(stream, data):
                told.add(UInt64(stream.rawValue), body: data)
                if !options.opensWindowsOnArrival { taken = (stream, data.byteCount) }
            case let .trailers(stream): told.add(6, UInt64(stream.rawValue))
            case let .end(stream): told.add(7, UInt64(stream.rawValue))
            case let .reset(stream, reset): told.add(8, UInt64(stream.rawValue), Int(reset.code.rawValue))
            case let .goingAway(last, code, data):
                told.add(9, UInt64(last.rawValue), Int(code.rawValue))
                told.add(10, data)
            case .needsMore: isDone = true
            }
            guard used >= 0, used <= waiting.count - at else { fatalError("used \(used) bytes of \(waiting.count - at)") }
            at += used
            if let taken { connection.didConsume(taken.count, on: taken.stream) }
        }
        waiting.removeFirst(at)
    }

    /// The same for HTTP/3, where each part of the server's bytes names its stream first: one of the three requests', the control stream, QPACK's two, or one more; and
    /// whether it's the stream's end.
    @Sendable private static func http3(_ input: RawSpan) -> FuzzOutcome {
        twice(input) { bytes, flags, step in
            var options = HTTP3ClientOptions(), told = Told()
            options.maximumFieldSectionSize = flags & 1 != 0 ? 300 : 300 << 10
            options.tableCapacity = flags & 2 != 0 ? 4096 : 0
            options.acceptsWebTransportStreams = flags & 4 != 0
            if flags & 8 != 0 { options.maximumBlockedStreams = 1 }
            var connection = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10), options: options)
            var streams: [UInt64: Stream] = [:], unblocked: [UInt64] = [], position = 0, next: UInt64 = 0
            func open(_ method: String) {
                let id = HTTP3StreamID(next)
                guard (try? connection.openStream(id, method: method, scheme: "https", authority: "example.com", path: "/", fields: HTTPFieldStore(), endStream: method != "POST")) != nil else { return }
                streams[next] = Stream()
                next += 4
            }
            func send() {
                while true {
                    var written: (stream: HTTP3StreamID, count: Int)?
                    if let segment = connection.nextSegment { written = (segment.stream, segment.byteCount) }
                    guard let written else { return }
                    connection.didSend(written.count, on: written.stream)
                }
            }
            for method in ["GET", "HEAD", "POST"] { open(method) }
            reading: while position + 1 < bytes.count {
                let turn = bytes[position]
                position += 1
                switch turn {
                case 0xFF: connection.releaseMemory()
                case 0xFC..<0xFF:
                    let id = UInt64(turn - 0xFC) * 4
                    connection.cancel(HTTP3StreamID(id))
                    streams[id]?.isOver = true
                case 0xFB: _ = connection.sendData(byteCount: 1000, endStream: false, on: HTTP3StreamID(8))
                case 0xFA: open("GET")
                case 0xF9: send()
                default:
                    let id = ([0, 4, 8, 3, 7, 11, 15, 1] as [UInt64])[Int(turn & 7)], count = min(Int(bytes[position]), bytes.count - position - 1), isEnd = turn & 8 != 0
                    position += 1
                    let end = position + count
                    if id & 3 != 0, streams[id] == nil { streams[id] = Stream() }
                    do throws(HTTP3Error) {
                        repeat {
                            let given = min(position + step, end)
                            if let stream = streams[id], !stream.isOver, !stream.hasEnd {
                                streams[id]!.waiting += bytes[position..<given]
                                streams[id]!.hasEnd = isEnd && given == end
                                try take(id, &streams, &connection, &told, &unblocked)
                            }
                            position = given
                        } while position < end
                        // (Those that waited go on when all of this is read, and in order: which comes first is otherwise the pieces' to say.)
                        while !unblocked.isEmpty {
                            let ids = Set(unblocked).sorted()
                            unblocked = []
                            for id in ids where streams[id]?.isOver == false { try take(id, &streams, &connection, &told, &unblocked) }
                        }
                    } catch {
                        told.hasFailed = true
                        break reading
                    }
                }
            }
            // (What it sends isn't compared: QPACK's answers are as many as the pieces.)
            told.finish()
            return told
        }
    }

    private struct Stream {
        var waiting: [UInt8] = [], hasEnd = false, isOver = false
    }

    private static func take(
        _ id: UInt64, _ streams: inout [UInt64: Stream], _ connection: inout HTTP3ClientConnection, _ told: inout Told, _ unblocked: inout [UInt64]
    ) throws(HTTP3Error) {
        let stream = streams[id]!
        var at = 0, isDone = false, over: [UInt64] = []
        while !isDone {
            var used = 0
            switch try connection.next(in: stream.waiting.span.bytes.extracting(at...), isFinished: stream.hasEnd, on: HTTP3StreamID(id), consumed: &used) {
            case let .head(stream, status): told.add(1, stream.rawValue, Int(status.code))
            case let .field(stream, field):
                told.add(2, stream.rawValue)
                told.add(3, field.name)
                told.add(4, field.value)
            case let .headEnd(stream, head): told.add(5, stream.rawValue, head.contentLength ?? -1)
            case let .data(stream, data): told.add(stream.rawValue, body: data)
            case let .trailers(stream): told.add(6, stream.rawValue)
            case let .end(stream):
                told.add(7, stream.rawValue)
                over.append(stream.rawValue)
            case let .reset(stream, reset):
                told.add(8, stream.rawValue, Int(reset.code.rawValue))
                over.append(stream.rawValue)
            // (Told of after what comes at once, and in pieces before the last of it.)
            case let .unblocked(stream): unblocked.append(stream.rawValue)
            case let .stopReceiving(stream, code):
                told.add(10, stream.rawValue, Int(code.rawValue))
                over.append(stream.rawValue)
            case let .webTransportStream(stream):
                told.add(11, stream.id.rawValue, Int(stream.session.rawValue))
                over.append(stream.id.rawValue)
            case let .goingAway(first): told.add(9, first.rawValue)
            case .needsMore: isDone = true
            }
            guard used >= 0, used <= stream.waiting.count - at else { fatalError("used \(used) bytes of \(stream.waiting.count - at)") }
            at += used
            if over.contains(id) { isDone = true }
        }
        streams[id]!.waiting.removeFirst(at)
        for id in over { streams[id]?.isOver = true }
    }

    // MARK: WebSockets' compression

    /// Messages of a server's. With the first byte's highest bit they're compressed by ours, each of the length that comes before it, and opened again; without it the
    /// lengths are those of compressed messages that somebody else wrote. They're opened at once by a connection's own decoder, and in pieces by one that it's lent.
    @Sendable private static func deflate(_ input: RawSpan) -> FuzzOutcome {
        guard input.byteCount > 2 else { return .fine(outputByteCount: 0) }
        let flags = input.byte(at: 0), step = 1 + Int(input.byte(at: 1) & 63)
        var agreed = PerMessageDeflate(), payloads: [[UInt8]] = [], rest = [UInt8](copying: input.extracting(2...))[...]
        (agreed.serverKeepsHistory, agreed.serverWindowBits, agreed.level, agreed.minimumByteCount) = (flags & 1 != 0, 8 + Int(flags >> 1 & 7), 1 + Int(flags >> 4 & 3) % 3, 1)
        while let count = rest.popFirst() {
            payloads.append(Array(rest.prefix(Int(count))))
            rest = rest.dropFirst(Int(count))
        }
        var bytes: [UInt8] = []
        if flags & 0x80 != 0 {
            var sender = Peer(.server, agreed), scratch = ByteBuffer(capacity: 1024)
            for payload in payloads {
                guard (try? sender.deflate.send(payload.span.bytes, as: .binary, on: &sender.socket, scratch: &scratch)) != nil else { return .wrong("a message can't be sent") }
                while sender.socket.hasOutput {
                    let segment = [UInt8](copying: sender.socket.segment(at: 0).bytes)
                    sender.socket.didSend(segment.count)
                    bytes += segment
                }
            }
        } else {
            // (Binary messages, in two frames if they're long enough.)
            for payload in payloads {
                let first = payload.count > 20 ? payload.count / 2 : payload.count
                bytes += frame(first == payload.count ? 0xC2 : 0x42, payload[..<first])
                if first < payload.count { bytes += frame(0x80, payload[first...]) }
            }
        }
        var one = Peer(.client, agreed), other = Peer(.client, agreed)
        let whole = one.open(bytes, by: max(bytes.count, 1), lends: false), pieces = other.open(bytes, by: step, lends: true)
        if flags & 0x80 != 0, whole.hasFailed || whole.messages != payloads { return .wrong("what's compressed doesn't open to the same") }
        if whole.hasFailed != pieces.hasFailed { return .wrong("at once: \(whole.hasFailed ? "refused" : "read"), in pieces: \(pieces.hasFailed ? "refused" : "read")") }
        return whole.messages == pieces.messages ? .fine(outputByteCount: 1 << 20) : .wrong("other messages in pieces than at once")
    }

    private static func frame(_ first: UInt8, _ payload: ArraySlice<UInt8>) -> [UInt8] { [first] + (payload.count < 126 ? [UInt8(payload.count)] : [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]) + payload }

    private struct Peer: ~Copyable {
        var socket: WebSocketConnection, deflate: WebSocketDeflate, coders = WebSocketDeflateCoders()

        init(_ role: WebSocketRole, _ agreed: PerMessageDeflate) {
            var options = WebSocketOptions()
            options.allowsCompressedMessages = true
            socket = WebSocketConnection(role: role, options: options)
            deflate = WebSocketDeflate(agreed, role: role, maximumMessageByteCount: 1 << 16)
        }

        mutating func open(_ bytes: [UInt8], by step: Int, lends: Bool) -> (messages: [[UInt8]], hasFailed: Bool) {
            var messages: [[UInt8]] = [], message = ByteBuffer(capacity: 512), at = 0
            do throws(WebSocketError) {
                while at < bytes.count {
                    let end = min(at + step, bytes.count)
                    var piece = bytes.span.bytes.extracting(at..<end), isDone = false
                    at = end
                    while !isDone {
                        switch try socket.next(in: &piece) {
                        case let .message(part):
                            // (What wouldn't get smaller is sent as it is.)
                            guard part.isCompressed else {
                                if part.isFirst { messages.append([]) }
                                messages[messages.count - 1] += [UInt8](copying: part.bytes)
                                continue
                            }
                            let isWhole = lends ? try deflate.open(part, into: &message, &socket, lending: &coders) : try deflate.open(part, into: &message, &socket)
                            if isWhole { messages.append([UInt8](copying: message.unread)) }
                        case .needsMore, .close: isDone = true
                        case .ping, .pong: break
                        }
                    }
                }
            } catch { return (messages, true) }
            return (messages, false)
        }
    }

    // MARK: Seeds

    @Sendable private static func urlSeeds() -> [[UInt8]] {
        let texts = [
            "https://example.com/a/b?c=d#e", "http://u:p@h.example:8080/../%2e%2E/./x", "//[::1]:80/", "?q", "../../x y", "http://0x7f.1/", "https://a.b/", "HTTP://EXAMPLE.com",
            "http://[fe80::1%25en0]/\u{E9}", "https://example.com/" + String(repeating: "abc/", count: 30) + "..?%zz",
        ]
        return texts.flatMap { text in [0, 1, 14, 15].map { [$0] + Array(text.utf8) } }
    }

    @Sendable private static func fieldSeeds() -> [[UInt8]] {
        ["a, b;q=1.5, (c \"d\\\"\" ;x);y=?1", "a=1, b=:aGk=:;c, d=@1659578233, e=%\"f%c3%bc\"", "\"abc\";a=b", "-999999999999999", "u=3, i", "a=1, a=(1 2);b;b=3, c;d=?0"].map { Array($0.utf8) }
    }

    /// The application's turns as they are, and each of the server's parts behind its length.
    private static func said(_ flags: UInt8, _ parts: [[UInt8]]) -> [UInt8] { [flags, 4] + parts.flatMap { $0.count == 1 && $0[0] >= 0xF9 ? $0 : [UInt8($0.count - 1)] + $0 } }

    @Sendable private static func http2Seeds() -> [[UInt8]] {
        func frame(_ type: UInt8, _ flags: UInt8, _ stream: UInt8, _ payload: [UInt8]) -> [UInt8] { [0, UInt8(payload.count >> 8), UInt8(truncatingIfNeeded: payload.count), type, flags, 0, 0, 0, stream] + payload }
        let settings = frame(4, 0, 0, [0, 3, 0, 0, 0, 100, 0, 4, 0, 1, 0, 0]), field: [UInt8] = [0x40, 0x88, 0x25, 0xA8, 0x49, 0xE9, 0x5B, 0xA9, 0x7D, 0x7F, 0x89, 0x25, 0xA8, 0x49, 0xE9, 0x5B, 0xB8, 0xE8, 0xB4, 0xBF]
        let length: [UInt8] = [0x0F, 0x0D, 1, 0x35] // `content-length: 5`
        return [
            said(2, [settings, frame(1, 4, 1, [0x88] + field + [0xBE]), frame(0, 1, 1, Array("hello".utf8)), [0xF9]]),
            said(2, [settings, frame(1, 0, 1, []), [0xFF], frame(9, 4, 1, [0x88] + field), [0xFF], frame(0, 8, 1, [3, 65, 66, 0, 0, 0]), frame(0, 1, 1, [])]),
            said(3, [settings, frame(1, 4, 1, [0x88] + field + field + field + field + field), [0xFF], frame(1, 4, 3, [0x88, 0xBE]), frame(3, 0, 3, [0, 0, 0, 8])]),
            said(6, [frame(4, 0, 0, [0, 1, 0, 0, 0, 0]), [0xFC], frame(1, 4, 1, [0x20, 0x88]), frame(8, 0, 0, [0, 0, 0, 9]), frame(6, 0, 0, Array(1...8)), [0xFB], [0xF9], frame(7, 0, 0, [0, 0, 0, 1, 0, 0, 0, 0, 65])]),
            said(2, [settings + frame(1, 4, 1, [0x88] + length) + frame(0, 0, 1, Array("hel".utf8)) + frame(0, 0, 1, Array("lo".utf8)) + frame(1, 5, 1, field) + frame(1, 5, 3, [0x88] + length)]),
        ]
    }

    @Sendable private static func http3Seeds() -> [[UInt8]] {
        /// A stream's number here, its bytes, and whether they're its last.
        func part(_ stream: UInt8, _ bytes: [UInt8], isEnd: Bool = false) -> [UInt8] { [stream | (isEnd ? 8 : 0), UInt8(bytes.count)] + bytes }
        func frame(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] { [type, UInt8(payload.count)] + payload }
        let control = part(3, [0] + frame(4, [1, 0x50, 0, 7, 16])), ok = frame(1, [0, 0, 0xD9]), body = frame(0, Array("hello".utf8))
        // RFC 9204's examples: the encoder's stream, whose first byte says what it is, and a section that refers to its second entry.
        let table: [UInt8] = [2, 0x3F, 0xBD, 0x01, 0x4A] + Array("custom-key".utf8) + [0x0C] + Array("custom-value".utf8) + [0x02], waits = frame(1, [3, 0x80, 0xD9, 0x10, 0x11])
        let parts: [(UInt8, [[UInt8]])] = [
            (2, [control, part(0, ok + body, isEnd: true), part(1, ok, isEnd: true), [0xF9]]), (2, [control, part(0, waits + body), [0xFF], part(4, table), part(0, [], isEnd: true)]),
            (2, [part(4, table), control, part(0, frame(1, [0, 0, 0xD8]) + waits + body + frame(0x21, [1, 2]) + frame(1, [0, 0, 0x23, 97, 98, 99, 1, 120]), isEnd: true), [0xFE]]),
            (6, [control, part(3, frame(7, [4])), part(5, [0x40, 0x54, 0, 1, 2]), part(7, [0x40, 0x41, 0, 1]), part(6, [0x21, 1]), [0xFA], [0xFB], [0xF9]]), (1, [control, part(2, ok + body), [0xFC], part(2, body, isEnd: true)]),
        ]
        return parts.map { [$0.0, 4] + $0.1.flatMap(\.self) }
    }

    @Sendable private static func deflateSeeds() -> [[UInt8]] {
        func messages(_ flags: UInt8, _ list: [[UInt8]]) -> [UInt8] { [flags, 6] + list.flatMap { [UInt8($0.count)] + $0 } }
        // RFC 7692's examples (7.2.3): "Hello" in a fixed block, again by the first, stored, and with a final block.
        let hello: [UInt8] = [0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00], again: [UInt8] = [0xF2, 0x00, 0x11, 0x00, 0x00], stored: [UInt8] = [0, 5, 0, 0xFA, 0xFF, 0x48, 0x65, 0x6C, 0x6C, 0x6F, 0], final: [UInt8] = [0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0, 0]
        let text = Array(String(repeating: "a message, and another message; ", count: 6).utf8)
        return [messages(0x0F, [hello, again]), messages(0x0E, [hello, stored, final]), messages(0x0F, [stored + hello, [], again]), messages(0x8F, [text, text, [1], []]), messages(0xBE, [text, Array(0..<200)]), messages(0x91, [text, text])]
    }
}
