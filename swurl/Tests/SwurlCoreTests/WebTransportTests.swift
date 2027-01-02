import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import HTTP3
import HTTPBytes
import SwurlCore
import Testing
import WebTransport

/// Sessions with a scripted server, whose every byte is written here (draft-ietf-webtrans-http3-17).
@Suite struct WebTransportTests {
    typealias Step = ScriptedQUICServer.Step

    // MARK: - What a server writes

    static func varint(_ value: UInt64) -> [UInt8] {
        let count = value < 0x40 ? 1 : value < 0x4000 ? 2 : value < 0x4000_0000 ? 4 : 8
        let word = value | UInt64(count.trailingZeroBitCount) << UInt64(8 * count - 2)
        return (0..<count).map { UInt8(truncatingIfNeeded: word >> UInt64(8 * (count - 1 - $0))) }
    }

    static func frame(_ type: UInt64, _ payload: [UInt8]) -> [UInt8] { varint(type) + varint(UInt64(payload.count)) + payload }

    /// The control stream (the server's first that goes one way), with extended CONNECT, datagrams, and WebTransport.
    static let settings = Step.send([0] + frame(4, [(8, 1), (0x33, 1), (0x20B8_933B, 1)].flatMap { varint($0.0) + varint($0.1) }), on: 3, isFinal: false)
    /// 200, from QPACK's static table.
    static let accepts = Step.send(frame(1, [0, 0, 0xD9]), on: 0, isFinal: false)
    static func capsule(_ type: UInt64, _ value: [UInt8] = [], isFinal: Bool = false) -> Step { .send(frame(0, frame(type, value)), on: 0, isFinal: isFinal) }

    static func server(_ steps: [Step], unidirectionalStreamCount: UInt64? = 100, sendsAgain: Bool = true) throws -> ScriptedQUICServer {
        var options = ScriptedQUICServer.Options()
        options.sendsAgain = sendsAgain
        options.takesDatagrams = true
        options.unidirectionalStreamCount = unidirectionalStreamCount
        return try ScriptedQUICServer([[settings, .waitForRequest] + steps], options: options)
    }

    private static func connect(_ server: ScriptedQUICServer, protocols: [String] = []) throws -> WebTransportClient {
        var options = WebTransportClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        options.session.protocols = protocols
        return try WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/chat?room=1", options, until: Deadline(after: 20_000_000_000, from: now()))
    }

    /// `#expect` takes nothing that can't be copied: this is given what came of it.
    private func expect(_ isTrue: Bool, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(isTrue, comment, sourceLocation: sourceLocation)
    }

    private func stream(_ session: inout WebTransportClient, bidirectional: Bool = true) throws -> WebTransportStreamID {
        let stream = try session.openStream(bidirectional: bidirectional)
        return try #require(stream)
    }

    // MARK: - Sessions

    /// Programs started meanwhile don't get QUIC's socket.
    @Test(.timeLimit(.minutes(1))) func socketStaysInTheProcess() throws {
        let server = try Self.server([Self.accepts])
        do {
            let session = try Self.connect(server)
            #expect(OpenSockets.closedOnExec(SOCK_DGRAM, peerPort: server.port) == [true])
            _ = consume session
        }
        _ = server.stop()
    }

    @Test(.timeLimit(.minutes(1))) func streamsAndDatagrams() throws {
        let server = try Self.server([Self.accepts, .echo(skipping: 3)])
        do {
            var session = try Self.connect(server)
            // A header of three bytes says whose a stream is: 0x41, and the session's.
            let messages = [1, 1_000, 60_000].map { SampleBytes.random($0, seed: UInt64($0)) }
            var received: [WebTransportStreamID: [UInt8]] = [:], expected: [WebTransportStreamID: [UInt8]] = [:]
            for message in messages {
                let stream = try stream(&session)
                expect(session.write(message.span.bytes, to: stream, isLast: true) == message.count)
                expect(session.write(message.span.bytes, to: stream) == 0, "after its end")
                expected[stream] = message
                received[stream] = []
            }
            var datagrams: [[UInt8]] = []
            for index in 0..<5 { expect(session.sendDatagram([UInt8](repeating: UInt8(index), count: index * 200).span.bytes) == .queued) }
            let maximum = session.maximumDatagramByteCount
            expect(maximum > 1_000)
            expect(session.sendDatagram([UInt8](repeating: 0, count: maximum + 1).span.bytes) == .tooLarge)
            while datagrams.count < 5 || !expected.keys.allSatisfy({ session.isOver($0) }) {
                switch try session.next() {
                case .datagrams: while session.readDatagram({ datagrams.append([UInt8](copying: $0)) }) {}
                case let .readable(id): while session.read(from: id, { received[id]!.append(copying: $0); return $0.byteCount }) > 0 {}
                default: Issue.record("something else")
                }
            }
            #expect(received == expected)
            #expect(datagrams.map(\.count) == [0, 200, 400, 600, 800])
            session.close(code: 77, message: "done")
            if case .closed(77, "done") = session.failure {} else { Issue.record("not closed") }
        }
        let client = try #require(server.stop().first)
        #expect(client.violations.isEmpty, "\(client.violations)")
        // The CONNECT, then the capsule that closes, and the end.
        let request = try #require(client.streams[0])
        #expect(request.isComplete && request.received.first == 1)
        #expect(Array(request.received.suffix(12)) == Self.frame(0, Self.frame(0x2843, [0, 0, 0, 77] + Array("done".utf8))).suffix(12))
        #expect(client.closeCode == 0x100)
    }

    /// The server's own streams, both kinds, with datagrams and one of them from before it accepted.
    @Test(.timeLimit(.minutes(1))) func serversStreams() throws {
        let server = try Self.server([
            // (Kinds 0x54 and 0x41, of session 0.)
            .send([0x40, 0x54, 0] + Array("early".utf8), on: 7, isFinal: true), .send([0x40, 0x54, 0, 1], on: 11, isFinal: false), .waitForDelivery, .reset(on: 11, code: 0x52E4_A40F_A8DB + 3, reliableSize: nil),
            .datagram([0] + Array("first".utf8)), .waitForDelivery, Self.accepts,
            .send([0x40, 0x41, 0] + Array("question".utf8), on: 1, isFinal: true), .waitForStreamEnd(1),
            Self.capsule(0x78AE), Self.capsule(0x2843, [0, 0, 1, 2] + Array("bye".utf8), isFinal: true),
        ])
        do {
            var session = try Self.connect(server)
            var texts: [UInt64: String] = [:], datagrams: [String] = [], isDraining = false, resets: [WebTransportClientEvent] = [], end: (UInt32, String)?
            while end == nil {
                do {
                    let event = try session.next()
                    switch event {
                    case .datagrams: while session.readDatagram({ datagrams.append(String(decoding: $0, as: UTF8.self)) }) {}
                    case let .streamOpened(id), let .readable(id):
                        while session.read(from: id, { texts[id.rawValue, default: ""] += String(decoding: $0, as: UTF8.self); return $0.byteCount }) > 0 {}
                        if session.isOver(id), id.isBidirectional { expect(session.write(("answer" as StaticString).bytes, to: id, isLast: true) == 6) }
                    case .draining: isDraining = true
                    case .reset: resets.append(event)
                    default: Issue.record("something else")
                    }
                } catch {
                    guard case let .closed(code, message) = error else { throw error }
                    end = (code, message)
                }
            }
            #expect(texts == [7: "early", 1: "question"])
            #expect(datagrams == ["first"])
            #expect(isDraining)
            #expect(resets == [.reset(WebTransportStreamID(11), code: 3)])
            expect(end?.0 == 258 && end?.1 == "bye")
        }
        let client = try #require(server.stop().first)
        #expect(client.violations.isEmpty, "\(client.violations)")
        #expect(client.streams[1]?.received == Array("answer".utf8))
    }

    /// Resets and stops, both ways, with the application's codes: the first bytes of a stream arrive whatever becomes of it.
    @Test(.timeLimit(.minutes(1))) func resets() throws {
        func code(_ value: UInt64) -> UInt64 { 0x52E4_A40F_A8DB + value + value / 0x1E }
        let server = try Self.server([
            Self.accepts, .waitForStream(4), .reset(on: 4, code: code(7), reliableSize: nil), .stop(on: 4, code: code(30)), .waitForReset(on: 8), .echo(skipping: 3),
        ])
        do {
            var session = try Self.connect(server)
            let first = try stream(&session), second = try stream(&session), third = try stream(&session, bidirectional: false)
            session.write(("hello" as StaticString).bytes, to: first)
            session.write(("never" as StaticString).bytes, to: second)
            session.reset(second, code: 41)
            session.stop(second, code: 5)
            expect(session.isOver(second) && session.write(("more" as StaticString).bytes, to: second) == 0)
            session.write(("one way" as StaticString).bytes, to: third, isLast: true)
            var events: Set<WebTransportClientEvent> = []
            while events.count < 2 { try events.insert(session.next()) }
            #expect(events == [.reset(first, code: 7), .stopped(first, code: 30)])
            expect(session.isOver(first) && session.write(("more" as StaticString).bytes, to: first) == 0)
            // (Over both ways, all three.)
            session.close()
        }
        let client = try #require(server.stop().first)
        #expect(client.violations.isEmpty, "\(client.violations)")
        let second = try #require(client.streams[8])
        #expect(second.resetCode == code(41))
        #expect(second.reliableSize == 3)
        #expect(second.stopCode == code(5))
        #expect(second.received.prefix(3) == [0x40, 0x41, 0])
        #expect(client.streams[14]?.received == [0x40, 0x54, 0] + Array("one way".utf8) && client.streams[14]?.isComplete == true)
    }

    // MARK: - Failures

    @Test(.timeLimit(.minutes(1))) func refusals() throws {
        // 404, from QPACK's static table.
        let refusing = try Self.server([.send(Self.frame(1, [0, 0, 0xDB]), on: 0, isFinal: true)])
        #expect { _ = try Self.connect(refusing) } throws: { if case .refused(.notFound) = $0 as? WebTransportFailure { true } else { false } }
        _ = refusing.stop()

        var options = ScriptedQUICServer.Options()
        options.takesDatagrams = true
        let plain = try ScriptedQUICServer([[.send([0] + Self.frame(4, []), on: 3, isFinal: false)]], options: options)
        #expect { _ = try Self.connect(plain) } throws: { if case .unavailable(.unsupported) = $0 as? WebTransportFailure { true } else { false } }
        _ = plain.stop()

        let deaf = try ScriptedQUICServer([[Self.settings]])
        #expect { _ = try Self.connect(deaf) } throws: { if case .unavailable(.requirementsNotMet) = $0 as? WebTransportFailure { true } else { false } }
        _ = deaf.stop()

        #expect { _ = try WebTransportClient.connect(to: "http://127.0.0.1/") } throws: { if case .transfer = $0 as? WebTransportFailure { true } else { false } }
    }

    /// What ends a session: the server's end of its stream, a reset, a close of the connection, and what breaks the rules.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ([.send([], on: 0, isFinal: true)], "closed 0"), ([.reset(on: 0, code: 0x10C, reliableSize: nil)], "cut"), ([.close(code: 0)], "transfer"),
        // A capsule WebTransport prohibits over HTTP/3; a datagram without its number; a stream that takes the control stream's place.
        ([capsule(0x190B_4D3E, [0])], "violation"), ([.datagram([])], "violation"), ([.send([0], on: 7, isFinal: false)], "violation"),
    ] as [([Step], String)]) func ends(steps: [Step], expected: String) throws {
        let server = try Self.server([Self.accepts, .waitForStream(4)] + steps)
        do {
            var session = try Self.connect(server)
            let stream = try stream(&session)
            session.write(("x" as StaticString).bytes, to: stream)
            var end = ""
            while end.isEmpty {
                do {
                    if try session.next() == .datagrams { while session.readDatagram({ _ in }) {} }
                } catch {
                    end = switch error {
                    case let .closed(code, _): "closed \(code)"
                    case .cut: "cut"
                    case .transfer: "transfer"
                    case .violation: "violation"
                    default: "\(error)"
                    }
                }
            }
            #expect(end == expected)
            do {
                _ = try session.openStream()
                Issue.record("a stream of a session that is over")
            } catch {}
        }
        _ = server.stop()
    }

    /// A time limit leaves the session as it was.
    @Test(.timeLimit(.minutes(1))) func timeLimits() throws {
        let server = try Self.server([Self.accepts, .echo(skipping: 3)])
        do {
            var session = try Self.connect(server)
            #expect({ do throws(WebTransportFailure) { _ = try session.next(until: Deadline(after: 1, from: now())) } catch { if case .timedOut = error { return true } }; return false }())
            session.sendDatagram(Array("still here".utf8))
            try expect(session.next() == .datagrams)
            // Nor does it wait any longer for the server's word when it's closed.
            session.close(until: Deadline(time: 1))
        }
        _ = server.stop()
    }

    @Test(.timeLimit(.minutes(1))) func text() throws {
        let server = try Self.server([Self.accepts, .echo(skipping: 3)])
        do {
            var session = try Self.connect(server), answer = ""
            let stream = try #require(try session.openStream())
            expect(session.write("half ", to: stream) == 5 && session.write("and half", to: stream, isLast: true) == 8)
            while !session.isOver(stream) {
                _ = try session.next()
                while session.read(from: stream, { answer += String(decoding: $0, as: UTF8.self); return $0.byteCount }) > 0 {}
            }
            #expect(answer == "half and half")
        }
        _ = server.stop()
    }

    /// A proxy that a session's URL goes through isn't passed by: there's no session. Those that `no_proxy` names need none.
    @Test(.timeLimit(.minutes(1))) func proxies() throws {
        let server = try Self.server([Self.accepts])
        var options = WebTransportClientOptions(), proxies = ProxySettings()
        options.transfer.tls.verifies = false
        func isRefused() -> Bool {
            do throws(WebTransportFailure) { _ = try WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/", options, until: .in(.seconds(20))) } catch {
                if case let .transfer(error) = error { return error.code == .couldNotConnect && error.message.contains("proxy") }
            }
            return false
        }
        // (Nobody is asked: there's nothing at these ports.)
        let proxy = try ProxyOptions(url: HTTPURL(parsing: Array("http://127.0.0.1:1".utf8).span.bytes))
        proxies.secure = proxy
        options.transfer.proxies = proxies
        #expect(isRefused())
        (proxies.secure, proxies.first) = (nil, proxy)
        options.transfer.proxies = proxies
        #expect(isRefused())
        proxies.bypassed = Array("127.0.0.1".utf8)
        options.transfer.proxies = proxies
        #expect(try !WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/", options, until: .in(.seconds(20))).isResumed)
        #expect(server.stop().count == 1)
    }
}
