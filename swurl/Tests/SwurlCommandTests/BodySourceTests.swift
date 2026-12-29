import Bytes
import BytesCrypto
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// Bodies that are made on the way (``BodySource``), over each version, one request at a time and with ``ParallelClient``: what the server gets, and that it never gets one
/// that looks whole and isn't.
@Suite(.timeLimit(.minutes(1))) struct BodySourceTests {
    enum Version: String, CaseIterable { case http1, http2, http3 }

    struct Way: CustomTestStringConvertible, CaseIterable {
        var version: Version, isParallel: Bool
        var testDescription: String { "\(version.rawValue)\(isParallel ? ", in parallel" : "")" }
        static let allCases = Version.allCases.flatMap { [Way(version: $0, isParallel: false), Way(version: $0, isParallel: true)] }
    }

    private struct OutOfPaper: Error {}

    /// Gives what it's told to, and notes what it's asked. After ``BodySourceState/notYet`` it wakes whoever asked at once, or only once it has started over.
    private final class Script: BodySource {
        enum Step {
            case give(String, BodySourceState)
            /// Nothing, from now on, and nobody is woken.
            case silence
            case fail
        }

        struct State {
            var next = 0
            /// What's left of a step that had no room.
            var rest: [UInt8]?
            var waker: BodyWaker?
            var readCount = 0, rewindCount = 0, endCount = 0, callsAfterEnd = 0
            var rooms: [Int] = []
        }

        private let steps: [Step], canRewind: Bool, wakes: Bool
        private let state = Mutex(State())
        var seen: State { state.withLock { $0 } }

        init(_ steps: [Step], canRewind: Bool = false, wakes: Bool = true) { (self.steps, self.canRewind, self.wakes) = (steps, canRewind, wakes) }

        func read(into bytes: inout OutputRawSpan) throws(BodySourceFailure) -> BodySourceState {
            let room = bytes.freeCapacity
            let (piece, result, waker) = state.withLock { state -> ([UInt8], BodySourceState?, BodyWaker?) in
                state.readCount += 1
                state.rooms.append(room)
                if state.endCount > 0 { state.callsAfterEnd += 1 }
                guard state.next < steps.count else { return ([], .end, nil) }
                if case .silence = steps[state.next] { return ([], .notYet, nil) }
                guard case let .give(text, result) = steps[state.next] else { return ([], nil, nil) }
                let all = state.rest ?? Array(text.utf8), piece = Array(all.prefix(room))
                guard piece.count == all.count else {
                    state.rest = Array(all.dropFirst(room))
                    return (piece, .more, nil)
                }
                (state.rest, state.next) = (nil, state.next + 1)
                return (piece, result, result == .notYet && (wakes || state.rewindCount > 0) ? state.waker : nil)
            }
            bytes.append(copying: piece.span.bytes)
            waker?.wake()
            guard let result else { throw BodySourceFailure(OutOfPaper()) }
            return result
        }

        func rewind() -> Bool {
            state.withLock { state in
                if state.endCount > 0 { state.callsAfterEnd += 1 }
                state.rewindCount += 1
                (state.next, state.rest) = (0, nil)
                return canRewind
            }
        }

        func attach(_ wake: BodyWaker) -> Bool {
            state.withLock { state in
                guard state.waker == nil else { return false }
                state.waker = wake
                return true
            }
        }

        func didEnd() { state.withLock { $0.endCount += 1 } }
    }

    // MARK: Requests

    private final class Answer: ParallelHandler {
        var status = 0, body: [UInt8] = [], onHead: (Int) -> Void = { _ in }
        func receiveHead(_ head: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition {
            onHead(Int(head.status.code))
            status = Int(head.status.code)
            return .deliver
        }

        func receiveBody(_ bytes: RawSpan) throws(TransferError) { body.append(copying: bytes) }
    }

    private struct Relay: ~Copyable, ResponseHandler, TransferObserver {
        let answer: Answer
        mutating func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition { try answer.receiveHead(head, bytes: bytes) }
        mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { try answer.receiveBody(bytes) }
    }

    private final class Supply: ParallelSupply {
        var transfers: [ParallelTransfer], failures: [TransferError?] = [], verdicts: [ParallelVerdict] = []
        init(_ transfers: [ParallelTransfer]) { self.transfers = transfers.reversed() }
        func nextTransfer() -> ParallelNext { transfers.popLast().map { .transfer($0) } ?? .none }
        func didEnd(_: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
            failures.append(failure)
            return verdicts.isEmpty ? .done : verdicts.removeFirst()
        }

        func didAbandon(_: ParallelTransfer) {}
    }

    /// The client is gone afterwards, with its connections.
    ///
    /// - Parameter isSecond: Whether another request goes before it, on the same connection.
    private static func send(
        _ body: RequestBody, to port: UInt16, _ way: Way, isSecond: Bool = false, _ change: (inout TransferOptions) -> Void = { _ in }, onHead: @escaping (Int) -> Void = { _ in }
    ) throws -> (failure: TransferError?, status: Int, body: String) {
        var options = TransferOptions()
        options.request.kind = .post
        options.request.body = body
        options.redirects.follows = true
        options.tls.verifies = false
        if way.version == .http2 { options.assumesHTTP2 = true }
        if way.version == .http3 { options.http3 = .only }
        change(&options)
        let url = try HTTPURL(parsing: Array("\(way.version == .http3 ? "https" : "http")://127.0.0.1:\(port)/".utf8).span.bytes), answer = Answer()
        answer.onHead = onHead
        var failure: TransferError?
        if way.isParallel {
            var limits = ParallelLimits()
            limits.maximumCount = 1
            let transfer = ParallelTransfer(url, options, handler: answer)
            options.request.body = .bytes([1])
            let supply = Supply((isSecond ? [ParallelTransfer(url, options, handler: Answer())] : []) + [transfer])
            try #require(ParallelClient(Client(), limits)).run(supply)
            failure = supply.failures.last ?? nil
        } else {
            var relay = Relay(answer: answer), info = TransferInfo()
            let client = Client()
            if isSecond {
                var other = options
                other.request.body = .bytes([1])
                try client.perform(url, other, handler: &relay, info: &info)
            }
            do { try client.perform(url, options, handler: &relay, info: &info) } catch { failure = error }
        }
        return (failure, answer.status, String(decoding: answer.body, as: UTF8.self))
    }

    // MARK: Servers

    private typealias QUICStep = ScriptedQUICServer.Step
    private static let quicSettings = QUICStep.send([0, 4, 0], on: 3, isFinal: false)
    /// HEADERS of an answer from QPACK's static table (25 is 200), and DATA.
    private static func quicAnswer(_ text: String) -> [UInt8] { [1, 3, 0, 0, 0xC0 | 25, 0, UInt8(text.utf8.count)] + Array(text.utf8) }

    /// What a server saw of the only request's body, and whether that looked like all of it.
    private struct Seen {
        var head = "", body = "", isWhole = false
    }

    /// Serves one request, which may never be all there.
    private static func serve(_ way: Way, _ request: (UInt16) throws -> Void) throws -> Seen {
        guard way.version != .http3 else {
            let server = try ScriptedQUICServer([[quicSettings, .waitForStreamEnd(0), .send(quicAnswer("ok"), on: 0, isFinal: true)]])
            try request(server.port)
            guard let stream = server.stop().first?.streams[0] else { return Seen() }
            // (HEADERS, then DATA frames of small bodies: a type and a length of one byte, or two.)
            var seen = Seen(isWhole: stream.isComplete && stream.resetCode == nil), rest = stream.received[...]
            while let type = rest.popFirst(), let first = rest.popFirst() {
                let size = first < 0x40 ? Int(first) : Int(first & 0x3F) << 8 | Int(rest.popFirst() ?? 0)
                if type == 0 { seen.body += String(decoding: rest.prefix(size), as: UTF8.self) }
                rest = rest.dropFirst(size)
            }
            return seen
        }
        let server = try ScriptedServer()
        server.start([way.version == .http1 ? [.readRequest, .send(Array("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8))]
                : [.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "ok"))]])
        try request(server.port)
        // (One that's gone at once was perhaps never heard.)
        return seen(server.stop().first ?? [], way.version)
    }

    private static func seen(_ bytes: [UInt8], _ version: Version) -> Seen {
        var seen = Seen()
        if version == .http2 {
            var rest = bytes.dropFirst(24)
            while rest.count >= 9 {
                let header = Array(rest.prefix(9)), size = Int(header[0]) << 16 | Int(header[1]) << 8 | Int(header[2])
                let payload = rest.dropFirst(9).prefix(size)
                rest = rest.dropFirst(9 + size)
                guard header[8] == 1, header[3] == 0 else { continue }
                seen.body += String(decoding: payload, as: UTF8.self)
                if header[4] & 1 != 0 { seen.isWhole = true }
            }
            return seen
        }
        guard let end = bytes.offset(of: [13, 10, 13, 10], from: 0) else { return seen }
        let head = RecordedHead(bytes[..<(end + 4)])
        seen.head = head.lines.joined(separator: "\n")
        var rest = bytes[(end + 4)...]
        guard head.isChunked else {
            seen.body = String(decoding: rest, as: UTF8.self)
            seen.isWhole = seen.body.utf8.count >= head.contentLength
            return seen
        }
        while let line = Array(rest).offset(of: [13, 10], from: 0), let size = Int(String(decoding: rest.prefix(line), as: UTF8.self), radix: 16) {
            guard size > 0 else {
                seen.isWhole = true
                break
            }
            seen.body += String(decoding: rest.dropFirst(line + 2).prefix(size), as: UTF8.self)
            rest = rest.dropFirst(line + 2 + size + 2)
        }
        return seen
    }

    // MARK: Whole bodies

    /// In pieces, with waits between them and before the end, or the end said along with the last.
    @Test(arguments: Way.allCases, [nil, 10]) func whole(_ way: Way, byteCount: Int?) throws {
        let scripts: [[Script.Step]] = [
            [.give("0123", .more), .give("45", .notYet), .give("", .notYet), .give("6789", .notYet), .give("", .end)],
            [.give("", .notYet), .give("0123456789", .end)],
            [.give("0123456789", .more), .give("", .end)],
        ]
        for steps in scripts {
            let source = Script(steps)
            let seen = try Self.serve(way) { port throws in
                let result = try Self.send(.source(source, byteCount: byteCount), to: port, way)
                #expect(result.failure == nil && result.status == 200 && result.body == "ok")
            }
            #expect(seen.body == "0123456789" && seen.isWhole)
            let state = source.seen
            #expect(state.endCount == 1 && state.callsAfterEnd == 0 && state.rewindCount == 0)
            if byteCount != nil { #expect(state.rooms.max() == 10 && (state.rooms.last == 0 || steps.count == 2)) }
        }
    }

    /// Nothing is a body, too.
    @Test(arguments: Way.allCases, [nil, 0]) func empty(_ way: Way, byteCount: Int?) throws {
        let source = Script([.give("", .notYet), .give("", .end)])
        let seen = try Self.serve(way) { port throws in #expect(try Self.send(.source(source, byteCount: byteCount), to: port, way).status == 200) }
        #expect(seen.body.isEmpty && seen.isWhole && source.seen.endCount == 1)
    }

    /// Larger than any buffer on the way, and no larger pieces than there's room for.
    @Test(arguments: Way.allCases, [false, true]) func large(_ way: Way, isKnown: Bool) throws {
        let text = String(repeating: "0123456789abcdef", count: 40_000), source = Script([.give(text, .notYet), .give(text, .more), .give("!", .end)])
        let count = 2 * text.utf8.count + 1
        guard way.version != .http3 else {
            // (Its length and its end; the pieces are the other tests'.)
            let server = try ScriptedQUICServer([[Self.quicSettings, .waitForStreamEnd(0), .send(Self.quicAnswer("ok"), on: 0, isFinal: true)]])
            let answer = try Self.send(.source(source, byteCount: isKnown ? count : nil), to: server.port, way)
            #expect(answer.body == "ok", "\(answer)")
            let stream = try #require(server.stop().first?.streams[0])
            #expect(stream.isComplete && stream.received.count > count && stream.received.last == UInt8(ascii: "!"))
            return
        }
        let window = HTTP2Script.frame(8, 0, 0, [0, 0x7F, 0, 0]) + HTTP2Script.frame(8, 0, 1, [0, 0x7F, 0, 0])
        let server = try ScriptedServer()
        server.start([way.version == .http1 ? [.readRequest, .send(Array("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8))]
                : [.readHead, .send(HTTP2Script.settings + window), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "ok"))]])
        #expect(try Self.send(.source(source, byteCount: isKnown ? count : nil), to: server.port, way) { $0.request.expectTimeout = .zero }.body == "ok")
        let seen = try Self.seen(#require(server.stop().first), way.version)
        #expect(seen.isWhole && seen.body == text + text + "!")
    }

    // MARK: Bodies that aren't whole

    enum Fault: CaseIterable { case fails, failsAtTheEnd, tooFew, tooMany, tooManyAtOnce, stuck, stuckAtTheEnd }

    @Test(arguments: Way.allCases, Fault.allCases) func broken(_ way: Way, _ fault: Fault) throws {
        for byteCount in [10, nil] {
            let steps: [Script.Step] = switch fault {
            case .fails: [.give("0123", .notYet), .fail]
            case .failsAtTheEnd: [.give("0123456789", .notYet), .fail]
            case .tooFew: [.give("0123", .more), .give("45", .end)]
            case .tooMany: [.give("0123456789", .notYet), .give("a", .end)]
            case .tooManyAtOnce: [.give("0123456789a", .end)]
            case .stuck: [.give("0123", .more), .give("", .more), .give("456789", .end)]
            case .stuckAtTheEnd: [.give("0123456789", .more), .give("", .more), .give("", .end)]
            }
            // (Any size is right for a body that has none.)
            if byteCount == nil, [.tooFew, .tooMany, .tooManyAtOnce].contains(fault) { continue }
            let source = Script(steps)
            let seen = try Self.serve(way) { port throws in
                let failure = try #require(Self.send(.source(source, byteCount: byteCount), to: port, way).failure)
                let isItsOwn = fault == .fails || fault == .failsAtTheEnd
                #expect(failure.code == (isItsOwn ? .readError : .sendError))
                #expect((failure.underlying is OutOfPaper) == isItsOwn)
            }
            #expect(!seen.isWhole, "\(seen)")
            // (All of them would be a whole request where its length was announced.)
            if byteCount != nil { #expect(seen.body.utf8.count < 10 && "0123456789".hasPrefix(seen.body)) }
            #expect(source.seen.endCount == 1 && source.seen.callsAfterEnd == 0)
        }
    }

    /// Only its stream ends: the server hears so, and then answers another's.
    @Test(arguments: [Version.http2, .http3]) func brokenBesideAnother(_ version: Version) throws {
        let source = Script([.give("0123", .notYet), .fail]), port: UInt16, stop: () -> Void
        if version == .http2 {
            let server = try ScriptedServer()
            server.start([[.readHead, .send(HTTP2Script.settings), .readReset(1), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "ok"))]])
            (port, stop) = (server.port, { _ = server.stop() })
        } else {
            let server = try ScriptedQUICServer([[Self.quicSettings, .waitForReset(on: 0), .send(Self.quicAnswer("ok"), on: 4, isFinal: true)]])
            (port, stop) = (server.port, { _ = server.stop() })
        }
        defer { stop() }
        var options = TransferOptions()
        options.request.kind = .post
        options.request.body = .source(source, byteCount: nil)
        options.tls.verifies = false
        if version == .http2 { options.assumesHTTP2 = true } else { options.http3 = .only }
        let url = try HTTPURL(parsing: Array("\(version == .http3 ? "https" : "http")://127.0.0.1:\(port)/".utf8).span.bytes), answer = Answer()
        let first = ParallelTransfer(url, options, handler: Answer())
        options.request.body = .bytes([1])
        let supply = Supply([first, ParallelTransfer(url, options, handler: answer)])
        try #require(ParallelClient(Client(), ParallelLimits())).run(supply)
        #expect(supply.failures.map { $0?.code } == [.readError, nil] && answer.body == Array("ok".utf8))
        withExtendedLifetime(first) { #expect(source.seen.endCount == 1) }
    }

    // MARK: Again

    enum Place: CaseIterable { case redirect, login, expectation, resend }

    /// The five places where a request is made again, but for 425, which only answers requests without a body: a source that can starts over, and with one that can't it's an error.
    @Test(arguments: [false, true], Place.allCases) func again(isParallel: Bool, _ place: Place) throws {
        for canRewind in [true, false] {
            let ok = ScriptedServer.Step.send(Array("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)), server = try ScriptedServer()
            func answer(_ head: String) -> ScriptedServer.Step { .send(Array("HTTP/1.1 \(head)\r\nContent-Length: 0\r\n\r\n".utf8)) }
            switch place {
            case .redirect: server.start([[.readRequest, answer("307 There\r\nLocation: /there"), .readRequest, ok]])
            // (The first asks what the server wants to know, without a body.)
            case .login:
                let challenge = "401 Who\r\nWWW-Authenticate: Digest realm=\"a\", qop=\"auth\", nonce="
                server.start([[.readRequest, answer("\(challenge)\"1\""), .readRequest, answer("\(challenge)\"2\", stale=true"), .readRequest, ok]])
            // (After the wait is over, and before the body's end.)
            case .expectation: server.start([[.readHead, .read(5), answer("417 No"), .waitForClose], [.readRequest, ok]])
            // (The connection was kept, and breaks once the request is there.)
            case .resend: server.start([[.readRequest, ok, .readRequest, .reset], [.readRequest, ok]])
            }
            let source = Script([.give("01234", .more), .give("56789", .notYet), .give("", .end)], canRewind: canRewind, wakes: place != .expectation)
            let failure = try Self.send(.source(source, byteCount: 10), to: server.port, Way(version: .http1, isParallel: isParallel), isSecond: place == .resend) { options in
                if place == .login {
                    options.request.credentials = Credentials(user: Array("a".utf8), password: SecretBytes(copying: Array("b".utf8).span.bytes))
                    options.request.schemes = .digest
                }
                if place == .expectation {
                    options.request.headers = [CustomHeader("Expect", "100-continue")!]
                    options.request.expectTimeout = .zero
                }
            }.failure
            let bytes = server.stop().flatMap(\.self), first = bytes.offset(of: Array("0123456789".utf8), from: 0), second = first.flatMap { bytes.offset(of: Array("0123456789".utf8), from: $0 + 1) }
            #expect(failure?.code == (canRewind ? nil : TransferErrorCode.rewindFailed))
            #expect(source.seen.rewindCount == 1 && source.seen.endCount == 1 && source.seen.callsAfterEnd == 0)
            // (The refused one was never whole.)
            #expect((first != nil) == (canRewind || place != .expectation) && (second != nil) == (canRewind && place != .expectation))
        }
    }

    /// One that wasn't asked for anything yet needn't start over.
    @Test(arguments: [false, true]) func againUnread(isParallel: Bool) throws {
        let server = try ScriptedServer()
        // (An `Expect` that's asked for goes with the next try, too, as curl does it.)
        server.start([[.readHead, .send(Array("HTTP/1.1 417 No\r\nContent-Length: 0\r\n\r\n".utf8)), .readHead, .send(Array("HTTP/1.1 100 Continue\r\n\r\n".utf8)), .readBody,
                       .send(Array("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))]])
        let source = Script([.give("01234", .end)])
        let result = try Self.send(.source(source, byteCount: 5), to: server.port, Way(version: .http1, isParallel: isParallel)) { options in
            options.request.headers = [CustomHeader("Expect", "100-continue")!]
            options.request.expectTimeout = .seconds(60)
        }
        #expect(result.failure == nil && result.status == 200 && source.seen.rewindCount == 0 && source.seen.endCount == 1)
        _ = server.stop()
    }

    /// Over streams: on the same connection, whose others go on.
    @Test(arguments: [false, true], [true, false]) func redirectedOverHTTP2(isParallel: Bool, canRewind: Bool) throws {
        let server = try ScriptedServer()
        server.start([[.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1, 307, [("location", "/there")], ends: true)),
                       .readStream(3), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "ok"))]])
        let source = Script([.give("01234", .notYet), .give("56789", .notYet), .give("", .end)], canRewind: canRewind)
        let failure = try Self.send(.source(source, byteCount: nil), to: server.port, Way(version: .http2, isParallel: isParallel)).failure
        #expect(failure?.code == (canRewind ? nil : TransferErrorCode.rewindFailed))
        #expect(source.seen.rewindCount == 1 && source.seen.endCount == 1)
        _ = server.stop()
    }

    /// A redirect that asks for something else has no use for the body: its source hears so before the next answer.
    @Test(arguments: [false, true]) func redirectedToAnother(isParallel: Bool) throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Array("HTTP/1.1 303 There\r\nLocation: /there\r\nContent-Length: 0\r\n\r\n".utf8)), .readRequest,
                       .send(Array("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))]])
        let source = Script([.give("01234", .end)])
        var ends: [Int] = []
        let result = try Self.send(.source(source, byteCount: nil), to: server.port, Way(version: .http1, isParallel: isParallel), onHead: { _ in ends.append(source.seen.endCount) })
        #expect(result.status == 200 && ends == [0, 1])
        #expect(source.seen.rewindCount == 0 && source.seen.endCount == 1)
        let bytes = try #require(server.stop().first)
        #expect(bytes.starts(with: Array("POST".utf8)))
    }

    // MARK: Heads

    /// Of an unknown size it's chunked, and nobody is asked whether it may come; of a large one that's known, as any other.
    @Test(arguments: [false, true]) func expectation(isParallel: Bool) throws {
        for byteCount in [nil, 2 << 20] {
            let source = Script([.give(String(repeating: "a", count: 2 << 20), .end)])
            let seen = try Self.serve(Way(version: .http1, isParallel: isParallel)) { port throws in
                _ = try Self.send(.source(source, byteCount: byteCount), to: port, Way(version: .http1, isParallel: isParallel)) { $0.request.expectTimeout = .zero }
            }
            #expect(seen.head.contains("Expect: 100-continue") == (byteCount != nil) && seen.head.contains("Transfer-Encoding: chunked") == (byteCount == nil))
            #expect(seen.isWhole)
        }
    }

    // MARK: Ends

    /// It's told once that nobody reads any more, though nobody ever did.
    @Test(arguments: [false, true]) func neverRead(isParallel: Bool) throws {
        let way = Way(version: .http1, isParallel: isParallel)
        // (Nobody listens there.)
        let port: UInt16 = 1
        let unreachable = Script([.give("a", .end)])
        #expect(try Self.send(.source(unreachable, byteCount: 1), to: port, way).failure?.code == .couldNotConnect)
        #expect(unreachable.seen.endCount == 1 && unreachable.seen.readCount == 0)
        let secure = try URLSchemes("=https", isForRedirects: false)
        let refused = Script([.give("a", .end)])
        #expect(try Self.send(.source(refused, byteCount: 1), to: port, way) { $0.schemes = secure }.failure?.code == .unsupportedProtocol)
        #expect(refused.seen.endCount == 1 && refused.seen.readCount == 0)
    }

    /// A transfer that's never started, and those that are given up with another.
    @Test(arguments: [1, 3]) func abandoned(maximumCount: Int) throws {
        let url = try HTTPURL(parsing: Array("http://127.0.0.1:1/".utf8).span.bytes)
        func transfer(_ source: Script) -> ParallelTransfer {
            var options = TransferOptions()
            (options.request.kind, options.request.body) = (.post, .source(source, byteCount: nil))
            return ParallelTransfer(url, options, handler: Answer())
        }
        let unused = Script([]), sources = (0..<3).map { _ in Script([]) }
        do { _ = transfer(unused) }
        #expect(unused.seen.endCount == 1)
        let transfers = sources.map(transfer), supply = Supply(transfers)
        supply.verdicts = [.stop]
        var limits = ParallelLimits()
        limits.maximumCount = maximumCount
        try #require(ParallelClient(Client(), limits)).run(supply)
        // (One that was never asked for ends with the transfer.)
        withExtendedLifetime(transfers) { #expect(sources.map(\.seen.endCount) == [1, 1, maximumCount == 1 ? 0 : 1]) }
    }

    /// A source that says nothing more is waited for as long as the transfer may take.
    @Test(arguments: Way.allCases) func silent(_ way: Way) throws {
        let source = Script([.give("0123", .notYet), .silence])
        let seen = try Self.serve(way) { port throws in
            let failure = try Self.send(.source(source, byteCount: 10), to: port, way) { $0.connection.transferTimeout = .milliseconds(200) }.failure
            #expect(failure?.code == .timedOut)
        }
        #expect(!seen.isWhole && source.seen.endCount == 1)
    }

    /// Another try of the same transfer goes on with the source it has.
    @Test func triedAgain() throws {
        for canRewind in [true, false] {
            let server = try ScriptedServer(), ok = ScriptedServer.Step.send(Array("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))
            server.start([[.readRequest, ok, .readRequest, ok]])
            var options = TransferOptions()
            let source = Script([.give("01234", .end)], canRewind: canRewind)
            (options.request.kind, options.request.body) = (.post, .source(source, byteCount: nil))
            let supply = try Supply([ParallelTransfer(HTTPURL(parsing: Array("http://127.0.0.1:\(server.port)/".utf8).span.bytes), options, handler: Answer())])
            supply.verdicts = [.again(after: 0)]
            do { try #require(ParallelClient(Client(), ParallelLimits())).run(supply) }
            #expect(supply.failures.map { $0?.code } == [nil, canRewind ? nil : .rewindFailed])
            #expect(source.seen.rewindCount == 1 && source.seen.endCount == 1 && source.seen.callsAfterEnd == 0)
            _ = server.stop()
        }
    }

    /// Options are values: the second request that has them hasn't the body, and the first isn't disturbed.
    @Test(arguments: [false, true]) func usedTwice(isParallel: Bool) throws {
        let way = Way(version: .http1, isParallel: isParallel), source = Script([.give("a", .end)])
        _ = try Self.serve(way) { port throws in
            #expect(try Self.send(.source(source, byteCount: nil), to: port, way).status == 200)
            #expect(try Self.send(.source(source, byteCount: nil), to: port, way).failure?.code == .sendError)
        }
        #expect(source.seen.endCount == 1 && source.seen.callsAfterEnd == 0)
    }

    /// Whoever wakes a request that's over, and whose client is gone, wakes nobody: not a queue that has its descriptor now, either.
    @Test(arguments: Way.allCases) func wokenAfterTheEnd(_ way: Way) throws {
        let source = Script([.give("a", .notYet), .give("", .end)])
        _ = try Self.serve(way) { port throws in #expect(try Self.send(.source(source, byteCount: nil), to: port, way).status == 200) }
        let waker = try #require(source.seen.waker)
        var queues: [Watch] = []
        for _ in 0..<32 { try queues.append(#require(Watch())) }
        waker.wake()
        for queue in queues { #expect(queue.queue.wait(until: Deadline(time: 0)) == 0) }
    }

    private final class Watch {
        var queue: EventQueue
        init?() {
            guard let queue = EventQueue() else { return nil }
            self.queue = queue
        }
    }
}
