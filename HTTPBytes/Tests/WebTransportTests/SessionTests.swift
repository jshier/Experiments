import Bytes
import HTTP3
import HTTPBytes
import Testing
import WebTransport

@Suite struct SessionTests {
    static func limited(_ data: UInt64 = 1_000, _ bidirectional: UInt64 = 2, _ unidirectional: UInt64 = 4) -> WebTransportOptions {
        var options = WebTransportOptions()
        options.maximumUnreadByteCount = data
        options.maximumBidirectionalStreamCount = bidirectional
        options.maximumUnidirectionalStreamCount = unidirectional
        return options
    }

    /// An open session, and nothing said yet.
    static func established(_ options: WebTransportOptions = WebTransportOptions(), settings: [UInt64: UInt64] = Server.settings()) throws -> Harness {
        var harness = try Harness.open(options, settings: settings)
        harness.receive(Server.head())
        #expect(harness.log == ["established"])
        harness.log = []
        #expect(harness.takeSent() == [])
        return harness
    }

    // MARK: - Opening

    @Test func requirements() throws {
        let all = WebTransportTransport(takesDatagrams: true, hasReliableReset: true), plain = WebTransportTransport(takesDatagrams: true, hasReliableReset: false)
        let draft15: UInt64 = 0x2C7C_F000, draft7: UInt64 = 0xC671_706A, draft2: UInt64 = 0x2B60_3742
        func error(_ settings: [UInt64: UInt64], _ transport: WebTransportTransport) -> WebTransportOpenError? {
            do throws(WebTransportOpenError) { _ = try Harness.open(settings: settings, transport: transport) } catch { return error }
            return nil
        }
        #expect(error(Server.settings(), all) == nil)
        #expect(error(Server.settings(), plain) == .requirementsNotMet, "draft 17 needs reliable resets")
        #expect(error(Server.settings(), WebTransportTransport(takesDatagrams: false, hasReliableReset: true)) == .requirementsNotMet)
        #expect(error(Server.settings([8: 0]), all) == .requirementsNotMet)
        #expect(error(Server.settings([0x33: 0]), all) == .requirementsNotMet)
        #expect(error(Server.settings([0x20B8_933B: 0]), all) == .unsupported)
        let versions: [([UInt64: UInt64], WebTransportVersion)] = [([draft15: 1], .draft15), ([draft7: 1], .older), ([draft2: 1], .older), ([draft15: 1, draft7: 1, draft2: 1], .draft15)]
        for (settings, version) in versions {
            let harness = try Harness.open(settings: settings.merging([8: 1, 0x33: 1]) { $1 }, transport: plain)
            #expect(harness.session.version == version)
        }
        let newest = try Harness.open(settings: Server.settings([draft15: 1, draft7: 1]))
        #expect(newest.session.version == .draft17)

        var options = HTTP3ClientOptions()
        WebTransportOptions().prepare(&options)
        var connection = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10), options: options)
        #expect(throws: WebTransportOpenError.noSettings) {
            _ = try WebTransportSession(opening: HTTP3StreamID(0), on: &connection, transport: all, authority: ("a" as StaticString).bytes, path: ("/" as StaticString).bytes)
        }
    }

    /// The settings a client sends: every draft's, and its limits, if there are any.
    @Test func settings() {
        var options = HTTP3ClientOptions()
        WebTransportOptions().prepare(&options)
        #expect(options.additionalSettings.map(\.id.rawValue) == [0x20B8_933B, 0x2C7C_F000, 0xC671_706A, 0x2B60_3742] && options.additionalSettings.allSatisfy { $0.value == 1 })
        #expect(options.receivesDatagrams && options.acceptsWebTransportStreams)
        options = HTTP3ClientOptions()
        Self.limited(.max, .max, 3).prepare(&options)
        #expect(options.additionalSettings.dropFirst(4) == [HTTP3Setting(.webTransportInitialMaxData, 1 << 62 - 1), HTTP3Setting(.webTransportInitialMaxStreamsBidi, 1 << 60),
                                                            HTTP3Setting(.webTransportInitialMaxStreamsUni, 3)])
    }

    /// The request, as the server's decoder reads it.
    @Test func request() throws {
        for (settings, token, draft) in [(Server.settings(), "webtransport-h3", ""), ([8: 1, 0x33: 1, 0x2B60_3742: 1], "webtransport", " sec-webtransport-http3-draft02=1")] {
            var options = WebTransportOptions(), fields = HTTPFieldStore()
            options.protocols = ["a", "b \"\\"]
            try fields.append(name: ("origin" as StaticString).bytes, value: ("https://a" as StaticString).bytes)
            var harness = try Harness.open(options, settings: settings, fields: fields)
            harness.flush()
            let sent = harness.sent, isSentEnd = harness.isSentEnd
            #expect(!isSentEnd)
            #expect(try Self.fields(sent) == ":method=CONNECT :protocol=\(token) :scheme=https :authority=example.com :path=/echo origin=https://a "
                + #"wt-available-protocols="a", "b \"\\""# + draft)
        }
        for name in ["", "é", "a\n"] {
            var options = WebTransportOptions()
            options.protocols = [name]
            #expect(throws: WebTransportOpenError.invalidProtocol) { _ = try Harness.open(options) }
        }
    }

    private static func fields(_ sent: [UInt8]) throws -> String {
        var parser = HTTP3FrameParser(streamKind: .request, role: .server), consumed = 0
        guard case let .headers(section) = try parser.next(in: sent.span.bytes, consumed: &consumed), consumed == sent.count else { return "?" }
        var decoder = QPACKDecoder(maximumTableCapacity: 0), store = HTTPFieldStore(), lines: [String] = []
        _ = try decoder.decode(section, stream: 0, into: &store)
        for index in 0..<store.count {
            let field = store.field(at: index)
            lines.append("\(String(decoding: field.name, as: UTF8.self))=\(String(decoding: field.value, as: UTF8.self))")
        }
        return lines.joined(separator: " ")
    }

    /// WT-Protocol is one String of those offered; what's malformed is none.
    @Test func protocols() throws {
        let failure = "failed \(HTTP3ErrorCode(rawValue: 0x0817_B3DD))"
        let cases: [([String], Int?, String)] = [
            (["\"b\""], 1, "established"), (["\"a\";x=1"], 0, "established"), ([], nil, failure), (["b"], nil, failure), (["1"], nil, failure), (["\"b\"", "\"b\""], nil, failure),
            (["\"c\""], nil, failure), (["\"b"], nil, failure),
        ]
        for (values, index, whenRequired) in cases {
            for isRequired in [false, true] {
                var options = WebTransportOptions()
                options.protocols = ["a", "b"]
                options.requiresProtocol = isRequired
                var harness = try Harness.open(options)
                // An interim head's is no choice.
                harness.receive(Server.head("103", ["wt-protocol": "\"a\""]))
                let fields: KeyValuePairs<String, String> = values.count == 2 ? ["wt-protocol": values[0], "wt-protocol": values[1]] : values.count == 1 ? ["wt-protocol": values[0]] : [:]
                harness.receive(Server.head("200", fields))
                #expect(harness.log == [isRequired || values == ["\"c\""] ? whenRequired : "established"], "\(values)")
                #expect(harness.session.protocolIndex == index)
            }
        }
        // Whoever offered nothing isn't told anything.
        var harness = try Harness.open()
        harness.receive(Server.head("200", ["wt-protocol": "\"c\""]))
        #expect(harness.log == ["established"])
    }

    /// A refusal is a response like any other, a redirect too; its body isn't read as capsules.
    @Test func refused() throws {
        for status in ["302", "404", "429"] {
            var harness = try Harness.open()
            harness.openPeerStream(15)
            harness.receiveDatagram([0, 65])
            harness.receive(Server.head(status) + Server.data(Server.close(1)) + Server.data([1, 2, 3]), isEnd: true)
            #expect(harness.log == ["holds 15", "refused \(status)"] && harness.session.state == .closed)
            harness.log = []
            harness.openPeerStream(19)
            harness.receiveDatagram([0, 65])
            #expect(harness.log == ["refused 19 \(HTTP3ErrorCode.webTransportSessionGone)"])
            let (stream, datagram, mayOpen) = (harness.session.nextHeldStream(), harness.session.readHeldDatagram { $0.byteCount }, harness.session.mayOpenStream(bidirectional: true))
            #expect(stream == nil && datagram == nil && !mayOpen)
            #expect(harness.takeSent() == [])
        }
    }

    // MARK: - Early streams and datagrams

    @Test func early() throws {
        var harness = try Harness.open()
        func id(_ index: UInt64) -> UInt64 { index % 2 == 0 ? 1 + 4 * index : 3 + 4 * (index + 3) }
        for index in 0..<17 as Range<UInt64> { harness.openPeerStream(id(index)) }
        for index in 0..<33 as Range<UInt8> { harness.receiveDatagram([0, 65 + index]) }
        harness.receiveDatagram([1, 65])
        #expect(harness.log.last == "refused 65 \(HTTP3ErrorCode.webTransportBufferedStreamRejected)" && harness.log.count == 17)
        harness.log = []
        harness.receive(Server.head())
        let held = (0..<16 as Range<UInt64>).map { "held \(id($0))" }, datagrams = (0..<32 as Range<UInt8>).map { "datagram \(String(decoding: [65 + $0], as: UTF8.self))" }
        #expect(harness.log == ["established"] + held + datagrams)
        #expect(harness.streams[1]?.headerByteCount == 3 && harness.streams[1]?.isSending == true && harness.streams[19]?.isSending == false)
        // Not only so many: so many bytes.
        harness = try Harness.open()
        for _ in 0..<5 { harness.receiveDatagram([0] + [UInt8](repeating: 65, count: 20_000)) }
        harness.receive(Server.head())
        #expect(harness.log.map(\.utf8.count) == [11, 20_009, 20_009, 20_009])
    }

    /// The memory of early datagrams goes with the last one read. (The harness reads all of them when the session opens.)
    @Test func earlyDatagramsMemory() throws {
        var harness = try Harness.open()
        #expect(harness.session.heldDatagramCapacity == 0)
        for _ in 0..<32 { harness.receiveDatagram([0] + [UInt8](repeating: 65, count: 1_200)) }
        #expect(harness.session.heldDatagramCapacity >= 32 * 1_202)
        harness.receive(Server.head())
        #expect(harness.log.count == 33 && harness.session.hasHeldDatagrams == false)
        #expect(harness.session.heldDatagramCapacity == 0)
    }

    @Test func peerStreams() throws {
        var harness = try Self.established()
        for cut in 1...4 { harness.openPeerStream(1 + 4 * UInt64(cut), cut: cut) }
        // Integers longer than they need to be.
        harness.openPeerStream(15, [0x80, 0, 0, 0x54, 0xC0, 0, 0, 0, 0, 0, 0, 0], cut: 5)
        #expect(harness.log == ["accepted 5", "accepted 9", "accepted 13", "accepted 17", "accepted 15"] && harness.streams[15]?.headerByteCount == 12)
        harness.log = []
        harness.openPeerStream(19, session: 4)
        #expect(harness.log == ["refused 19 \(HTTP3ErrorCode.webTransportBufferedStreamRejected)"], "nobody's session")
        harness.openPeerStream(23, session: 5)
        #expect(harness.log.last == "connection failed \(HTTP3ErrorCode.idError)")
    }

    @Test func datagrams() throws {
        var harness = try Self.established()
        harness.receiveDatagram([0, 72, 105])
        harness.receiveDatagram([0x40, 0, 72])
        harness.receiveDatagram([0])
        harness.receiveDatagram([1, 72])
        #expect(harness.log == ["datagram Hi", "datagram H", "datagram "])
        harness.receiveDatagram([])
        #expect(harness.log.last == "connection failed \(HTTP3ErrorCode.datagramError)")
        for (stream, header) in [(0, [0]), (4 * 63, [63]), (4 * 64, [0x40, 0x40]), (4 * 0x4000, [0x80, 0, 0x40, 0]), (4 << 30, [0xC0, 0, 0, 0, 0x40, 0, 0, 0])] as [(UInt64, [UInt8])] {
            let harness = try Harness.open(stream: stream)
            #expect(harness.session.datagramHeaderByteCount == header.count)
            let written = Harness.bytes { harness.session.writeDatagramHeader(to: &$0) }
            #expect(written == header)
        }
    }

    // MARK: - Streams of this end's

    @Test func streamBeginnings() throws {
        for (session, bytes) in [(0, [0]), (252, [0x40, 0xFC]), (4 * 0x4000, [0x80, 1, 0, 0]), (4 << 30, [0xC0, 0, 0, 1, 0, 0, 0, 0])] as [(UInt64, [UInt8])] {
            var harness = try Harness.open(stream: session)
            harness.receive(Server.head())
            let mayOpen = harness.session.mayOpenStream(bidirectional: true)
            let both = harness.openStream(session + 4), one = harness.openStream(14)
            #expect(mayOpen && both == [0x40, 0x41] + bytes && one == [0x40, 0x54] + bytes)
            #expect(harness.streams[14]?.headerByteCount == 2 + bytes.count && harness.streams[14]?.isReceiving == false && harness.streams[session + 4]?.isReceiving == true)
        }
        var harness = try Harness.open()
        let mayOpen = harness.session.mayOpenStream(bidirectional: true), writable = harness.session.writableByteCount(5)
        #expect(!mayOpen && writable == 0, "not before the server's answer")
    }

    // MARK: - Limits

    /// Without limits on both sides there are none: their capsules are ignored, even malformed.
    @Test(arguments: [false, true]) func noLimits(serverHasSome: Bool) throws {
        var harness = try Self.established(serverHasSome ? WebTransportOptions() : Self.limited(), settings: serverHasSome ? Server.limits(1, 1, 1) : Server.settings())
        #expect(harness.session.hasLimits == false)
        harness.receive(Server.data(Server.limit(Server.maxData, 0) + Server.capsule(Server.maxBidirectional, [1, 2, 3]) + Server.capsule(Server.maxUnidirectional)
                + Server.capsule(0x190B_4D41, [UInt8](repeating: 9, count: 100))))
        for index in 0..<20 as Range<UInt64> {
            let mayOpen = harness.session.mayOpenStream(bidirectional: true)
            #expect(mayOpen)
            _ = harness.openStream(4 + 4 * index)
            harness.openPeerStream(1 + 4 * index)
        }
        let writable = harness.session.writableByteCount(1 << 40)
        #expect(writable == 1 << 40)
        try harness.session.didRead(1 << 40, on: &harness.streams[4]!)
        #expect(!harness.log.contains { $0.hasPrefix("failed") } && !harness.session.needsOutput)
    }

    @Test func writingWithinLimits() throws {
        var harness = try Self.established(Self.limited(), settings: Server.limits(100, 1, 0))
        func mayOpen(_ harness: inout Harness, _ bidirectional: Bool) -> Bool { harness.session.mayOpenStream(bidirectional: bidirectional) }
        func writable(_ harness: inout Harness, _ count: Int) -> Int { harness.session.writableByteCount(count) }
        #expect([mayOpen(&harness, false), mayOpen(&harness, false), mayOpen(&harness, true)] == [false, false, true])
        #expect(harness.openStream(4).count == 3)
        #expect(mayOpen(&harness, true) == false)
        harness.flush()
        #expect(harness.takeSent() == ["bidi blocked 1", "uni blocked 0"], "each once")
        #expect(writable(&harness, 100) == 100)
        harness.session.didWrite(70, on: &harness.streams[4]!)
        #expect([writable(&harness, 31), writable(&harness, 1_000)] == [30, 30])
        harness.session.didWrite(30, on: &harness.streams[4]!)
        #expect(writable(&harness, 1) == 0)
        harness.flush()
        #expect(harness.takeSent() == ["data blocked 100"])
        #expect(writable(&harness, 1) == 0)
        #expect(harness.session.needsOutput == false, "once for a limit")
        harness.receive(Server.data(Server.limit(Server.maxData, 101) + Server.limit(Server.maxUnidirectional, 1) + Server.limit(Server.maxBidirectional, 1 << 60)))
        #expect(harness.log == ["data allowed", "streams allowed uni", "streams allowed bidi"])
        #expect(writable(&harness, 5) == 1)
        #expect([mayOpen(&harness, false), mayOpen(&harness, true)] == [true, true])
        harness.flush()
        #expect(harness.takeSent() == ["data blocked 101"])
        // Written, but never sent: a reset gives it back. (3 bytes of the final size are the header.)
        harness.session.didResetSending(&harness.streams[4]!, finalSize: 43)
        #expect(writable(&harness, 1_000) == 61)
        #expect(harness.streams[4]?.writtenByteCount == 40)
        // Told again: only what's less counts.
        harness.session.didResetSending(&harness.streams[4]!, finalSize: 90)
        harness.session.didResetSending(&harness.streams[4]!, finalSize: nil)
        #expect(writable(&harness, 1_000) == 61)
        harness.session.didResetSending(&harness.streams[4]!, finalSize: 33)
        #expect(writable(&harness, 1_000) == 71)
        // This end's half of the server's stream has no header.
        harness.openPeerStream(1)
        harness.session.didWrite(50, on: &harness.streams[1]!)
        harness.session.didResetSending(&harness.streams[1]!, finalSize: 20)
        #expect(writable(&harness, 1_000) == 51)
        // Its end was written, and then the server stopped it.
        harness.openPeerStream(5)
        harness.session.didWrite(10, on: &harness.streams[5]!)
        harness.session.didFinishSending(&harness.streams[5]!)
        #expect(writable(&harness, 1_000) == 41)
        harness.session.didResetSending(&harness.streams[5]!, finalSize: 4)
        #expect(writable(&harness, 1_000) == 47)
    }

    /// What was in the way and isn't any more isn't told.
    @Test func noLongerBlocked() throws {
        var harness = try Self.established(Self.limited(), settings: Server.limits(1, 0, 0))
        _ = harness.session.writableByteCount(2)
        _ = harness.session.mayOpenStream(bidirectional: true)
        _ = harness.session.mayOpenStream(bidirectional: false)
        #expect(harness.session.needsOutput == true)
        harness.receive(Server.data(Server.limit(Server.maxData, 5) + Server.limit(Server.maxUnidirectional, 1) + Server.limit(Server.maxBidirectional, 1)))
        #expect(harness.takeSent() == [])
    }

    @Test func readingWithinLimits() throws {
        var harness = try Self.established(Self.limited(), settings: Server.limits(0, 0, 1))
        harness.openPeerStream(1)
        try harness.session.didRead(499, on: &harness.streams[1]!)
        #expect(harness.session.needsOutput == false)
        try harness.session.didRead(1, on: &harness.streams[1]!)
        harness.flush()
        #expect(harness.takeSent() == ["max data 1500"])
        // What wasn't read of a reset stream counts, without its header.
        try harness.session.didReceiveReset(&harness.streams[1]!, finalSize: 3 + 1_500)
        #expect(harness.streams[1]?.readByteCount == 1_500)
        harness.flush()
        #expect(harness.takeSent() == ["max data 2500"])
        harness.openPeerStream(5)
        do {
            try harness.session.didReceiveReset(&harness.streams[5]!, finalSize: 3 + 1_001)
            Issue.record("one too many")
        } catch { harness.fail(error) }
        #expect(harness.log.last == "failed \(HTTP3ErrorCode.webTransportFlowControlError)" && harness.session.state == .closed)

        harness = try Self.established(Self.limited(), settings: Server.limits(0, 0, 1))
        harness.openPeerStream(1)
        do {
            try harness.session.didRead(1_001, on: &harness.streams[1]!)
            Issue.record("one too many")
        } catch { harness.fail(error) }
        // A header is no data: a reset that leaves only it; nor is a stream of this end's own header in the server's half.
        harness = try Self.established(Self.limited(10), settings: Server.limits(0, 1, 1))
        harness.openPeerStream(15)
        try harness.session.didReceiveReset(&harness.streams[15]!, finalSize: 3)
        _ = harness.openStream(4)
        try harness.session.didReceiveReset(&harness.streams[4]!, finalSize: 10)
        harness.flush()
        #expect(harness.takeSent() == ["max data 20"])
    }

    /// A limit is said again only once it's higher: one of nothing never is, whatever is read of it.
    @Test func readingWhereNothingIsAllowed() throws {
        var harness = try Self.established(Self.limited(0), settings: Server.limits(0, 0, 1))
        harness.openPeerStream(1)
        try harness.session.didRead(0, on: &harness.streams[1]!)
        harness.flush()
        #expect(harness.takeSent() == [])
        // Of one byte each is.
        harness = try Self.established(Self.limited(1), settings: Server.limits(0, 0, 1))
        harness.openPeerStream(1)
        try harness.session.didRead(0, on: &harness.streams[1]!)
        harness.flush()
        #expect(harness.takeSent() == [])
        try harness.session.didRead(1, on: &harness.streams[1]!)
        harness.flush()
        #expect(harness.takeSent() == ["max data 2"])
    }

    @Test func peerStreamsWithinLimits() throws {
        var harness = try Self.established(Self.limited(), settings: Server.limits(0, 0, 1))
        for index in 0..<4 as Range<UInt64> { harness.openPeerStream(15 + 4 * index) }
        harness.session.didFinishReceiving(&harness.streams[15]!)
        harness.session.didFinishReceiving(&harness.streams[15]!)
        #expect(harness.session.needsOutput == false, "one is over, not two")
        try harness.session.didReceiveReset(&harness.streams[19]!, finalSize: 3)
        harness.flush()
        #expect(harness.takeSent() == ["max uni 6"])
        for index in 4..<6 as Range<UInt64> { harness.openPeerStream(15 + 4 * index) }
        // One that goes both ways is over when both are.
        harness.openPeerStream(1)
        harness.openPeerStream(5)
        harness.session.didFinishReceiving(&harness.streams[1]!)
        harness.session.didFinishReceiving(&harness.streams[5]!)
        #expect(harness.session.needsOutput == false)
        harness.session.didFinishSending(&harness.streams[1]!)
        harness.session.didFinishSending(&harness.streams[1]!)
        harness.flush()
        #expect(harness.takeSent() == ["max bidi 3"])
        #expect(!harness.log.contains { $0.hasPrefix("failed") })
        harness.openPeerStream(39)
        #expect(harness.log.last == "failed \(HTTP3ErrorCode.webTransportFlowControlError)")
        // While the session isn't open yet, too.
        harness = try Harness.open(Self.limited(), settings: Server.limits(1, 1, 1))
        for index in 0..<3 as Range<UInt64> { harness.openPeerStream(1 + 4 * index) }
        #expect(harness.log == ["holds 1", "holds 5", "failed \(HTTP3ErrorCode.webTransportFlowControlError)"])
    }

    /// Limits that don't grow, or are too large; values that aren't one integer; what HTTP/3 doesn't have.
    @Test func capsulesThatEndTheSession() throws {
        let flow = HTTP3ErrorCode.webTransportFlowControlError, message = HTTP3ErrorCode.messageError
        let tooMany: UInt64 = 1 << 60 + 1
        let cases: [([UInt8], HTTP3ErrorCode)] = [
            (Server.limit(Server.maxData, 5), flow), (Server.limit(Server.maxData, 4), flow), (Server.limit(Server.maxBidirectional, 6), flow), (Server.limit(Server.maxUnidirectional, 7), flow),
            (Server.limit(Server.maxBidirectional, tooMany), flow), (Server.limit(Server.maxUnidirectional, tooMany), flow),
            (Server.limit(0x190B_4D43, tooMany), flow), (Server.limit(0x190B_4D44, tooMany), flow),
            (Server.capsule(Server.maxData), message), (Server.capsule(Server.maxData, [9, 9]), message), (Server.capsule(Server.maxData, [0x40]), message),
            (Server.capsule(Server.maxData, [UInt8](repeating: 0, count: 9)), message), (Server.capsule(0x190B_4D41, [0x40]), message),
            (Server.limit(0x190B_4D3E, 1), message), (Server.limit(0x190B_4D42, 1), message), (Server.capsule(0x190B_4D3E), message),
            (Server.capsule(0x78AE, [0]), message),
        ]
        for (capsule, code) in cases {
            var harness = try Self.established(Self.limited(), settings: Server.limits(5, 6, 7))
            harness.session.drain()
            harness.receive(Server.data(capsule))
            #expect(harness.log == ["failed \(code)"] && harness.session.state == .closed && !harness.session.needsOutput, "\(capsule)")
        }
        // Those that say nothing here.
        var harness = try Self.established(Self.limited(), settings: Server.limits(5, 6, 7))
        harness.receive(Server.data(Server.limit(0x190B_4D41, 3) + Server.limit(0x190B_4D43, 1 << 60) + Server.capsule(0, [1, 2]) + Server.capsule(0x17, [UInt8](repeating: 0, count: 5_000))))
        #expect(harness.log == [])
    }

    // MARK: - The end

    @Test func closedByTheServer() throws {
        let long = [UInt8](repeating: 97, count: 1_024), failure = "failed \(HTTP3ErrorCode.messageError)"
        let cases: [([UInt8], String)] = [
            (Server.close(0xDEAD_BEEF, Array("bye é".utf8)), "closed 3735928559 'bye é'"), (Server.close(0), "closed 0 ''"),
            (Server.close(7, long), "closed 7 '\(String(decoding: long, as: UTF8.self))'"),
            (Server.close(7, long + [97]), failure), (Server.close(7, [0xC3]), failure), (Server.capsule(0x2843, [0, 0, 1]), failure),
            ([], "closed 0 ''"), ([0x68], failure), (Server.capsule(0x17, [1, 2, 3]).dropLast(), failure),
        ]
        for (bytes, line) in cases {
            var harness = try Self.established()
            harness.receive(Server.data(bytes), isEnd: true)
            #expect(harness.log == [line] && harness.session.state == .closed)
            #expect(harness.isSentEnd == line.hasPrefix("closed"))
            #expect(harness.takeSent() == [])
        }
        // More after it.
        for more in [Server.data([0]), Server.data(Server.close(1)), Server.data(Server.capsule(0x17))] {
            for wire in [Server.data(Server.close(1)) + more, Server.data(Server.close(1) + more)] {
                var harness = try Self.established()
                harness.receive(wire)
                #expect(harness.log == ["closed 1 ''", failure])
            }
        }
        // Nothing of the session works any more, but a datagram that came before the end may only be looked at now; a reset says no more than that.
        var harness = try Self.established()
        harness.receive(Server.data(Server.close(1)))
        harness.openPeerStream(15)
        harness.receiveDatagram([0, 65])
        let mayOpen = harness.session.mayOpenStream(bidirectional: true), writable = harness.session.writableByteCount(1)
        #expect(harness.log.suffix(2) == ["refused 15 \(HTTP3ErrorCode.webTransportSessionGone)", "datagram A"] && !mayOpen && writable == 0)
        harness = try Self.established()
        harness.session.drain()
        harness.session.receiveReset()
        #expect(harness.session.state == .closed && !harness.session.needsOutput)
    }

    @Test func closedByTheClient() throws {
        var harness = try Self.established(Self.limited(), settings: Server.limits(1, 0, 0))
        let mayOpen = harness.session.mayOpenStream(bidirectional: true)
        #expect(!mayOpen)
        harness.session.close(code: 258, message: "héllo".utf8Span)
        harness.session.close(code: 1)
        #expect(harness.session.state == .closed && harness.session.needsOutput)
        harness.room = 3
        harness.flush()
        #expect(harness.isSentEnd && !harness.session.needsOutput)
        #expect(harness.takeSent() == ["close 258 'héllo'"])
        // What the server still says is no matter, though it's no capsule.
        harness.receive(Server.data(Server.close(9)) + Server.data([0x68, 0x43, 0xFF]), isEnd: true)
        #expect(harness.log == [])
        // Cut at a character.
        for (text, count) in [(String(repeating: "a", count: 1_025), 1_024), (String(repeating: "é", count: 513), 1_024), ("a" + String(repeating: "é", count: 512), 1_023),
                              (String(repeating: "😀", count: 257), 1_024), ("abc" + String(repeating: "😀", count: 256), 1_023)] {
            harness = try Self.established()
            harness.session.close(code: 0, message: text.utf8Span)
            harness.flush()
            #expect(harness.takeSent() == ["close 0 '\(String(decoding: Array(text.utf8)[..<count], as: UTF8.self))'"])
        }
    }

    @Test func draining() throws {
        var harness = try Self.established()
        harness.session.drain()
        harness.receive(Server.data(Server.capsule(0x78AE) + Server.capsule(0x78AE)))
        let mayOpen = harness.session.mayOpenStream(bidirectional: true)
        #expect(harness.log == ["draining"] && harness.session.isDraining && mayOpen)
        #expect(harness.takeSent() == ["drain"])
    }

    /// Capsules made while others are half written go after them, and say what holds then.
    @Test func outputInPieces() throws {
        for room in 1...12 {
            var harness = try Self.established(Self.limited(), settings: Server.limits(1, 1, 1))
            harness.room = room
            harness.openPeerStream(1)
            harness.session.drain()
            harness.session.frameOutput(on: &harness.connection)
            for _ in 0..<3 { try harness.session.didRead(500, on: &harness.streams[1]!) }
            harness.session.frameOutput(on: &harness.connection)
            harness.session.close(code: 3)
            harness.flush()
            #expect(harness.takeSent() == ["drain", "close 3 ''"])
            #expect(harness.isSentEnd == true)
        }
        var harness = try Self.established(Self.limited(), settings: Server.limits(1, 1, 1))
        harness.openPeerStream(1)
        for _ in 0..<3 { try harness.session.didRead(500, on: &harness.streams[1]!) }
        harness.flush()
        #expect(harness.takeSent() == ["max data 2500"])
    }

    /// Nothing waits for a stream that takes no more.
    @Test func outputOfADeadStream() throws {
        for isClosing in [false, true] {
            var harness = try Self.established()
            harness.session.drain()
            if isClosing { harness.session.close() }
            harness.connection.cancel(harness.session.id)
            harness.session.frameOutput(on: &harness.connection)
            #expect(harness.session.needsOutput == false)
            harness.session.frameOutput(on: &harness.connection)
            #expect(harness.takeSent() == [])
        }
    }

    // MARK: - Codes

    @Test func applicationCodes() {
        #expect(HTTP3ErrorCode(webTransport: 0).rawValue == 0x52E4_A40F_A8DB && HTTP3ErrorCode(webTransport: 0xFF).rawValue == 0x52E4_A40F_A9E2)
        #expect(HTTP3ErrorCode(webTransport: .max).rawValue == 0x52E5_AC98_3162)
        for code in Array(0..<200) + [0x1D, 0x1E, 0x1F, .max - 1, .max, 0x8000_0000] as [UInt32] { #expect(HTTP3ErrorCode(webTransport: code).webTransportCode == code) }
        // Every code there is is one of an application's, or reserved.
        var codes: [UInt32] = []
        for raw in 0x52E4_A40F_A8DB..<0x52E4_A40F_A8DB + 310 as Range<UInt64> {
            if let code = HTTP3ErrorCode(rawValue: raw).webTransportCode { codes.append(code) } else { #expect((raw - 0x21) % 0x1F == 0) }
        }
        #expect(codes == Array(0..<300))
        for raw in [0, 0x10C, 0x52E4_A40F_A8DA, 0x52E5_AC98_3163, .max] as [UInt64] { #expect(HTTP3ErrorCode(rawValue: raw).webTransportCode == nil) }
        #expect(HTTP3ErrorCode.webTransportSessionGone.webTransportCode == nil)
    }

    // MARK: - However it's cut

    /// A session's whole life, its input cut at every byte and into pieces of every small size: the same is told, and the same said.
    @Test func everyCut() throws {
        let stream = Server.head("103") + Server.head("200", ["wt-protocol": "\"b\"", "x": "y"]) + h3frame(0x21, [1, 2])
            + Server.data(Server.limit(Server.maxData, 90) + Server.capsule(0x17, [1, 2, 3, 4]) + Server.capsule(0x78AE) + Server.limit(Server.maxBidirectional, 70))
            + Server.data(Server.limit(Server.maxUnidirectional, 80)) + Server.data(Server.close(515, Array("so long é".utf8)))
        let expected = ["established", "data allowed", "draining", "streams allowed bidi", "streams allowed uni", "closed 515 'so long é'"]
        func check(_ pieces: [[UInt8]]) throws {
            var options = Self.limited()
            options.protocols = ["a", "b"]
            var harness = try Harness.open(options, settings: Server.limits(5, 6, 7))
            harness.receivePieces(pieces, isEnd: true)
            #expect(harness.log == expected && harness.session.protocolIndex == 1 && harness.isSentEnd, "\(pieces.map(\.count))")
            #expect(harness.takeSent() == [])
        }
        for size in 1...stream.count { try check(stride(from: 0, to: stream.count, by: size).map { Array(stream[$0..<min($0 + size, stream.count)]) }) }
        for cut in 0...stream.count { try check([Array(stream[..<cut]), Array(stream[cut...])]) }
        // Capsules cut into frames of every size.
        let capsules = Server.limit(Server.maxData, 90) + Server.capsule(0x17, [1, 2, 3, 4]) + Server.close(515, Array("so long é".utf8))
        for size in 1...capsules.count {
            var harness = try Self.established(Self.limited(), settings: Server.limits(5, 6, 7))
            harness.receive(stride(from: 0, to: capsules.count, by: size).flatMap { Server.data(Array(capsules[$0..<min($0 + size, capsules.count)])) }, isEnd: true)
            #expect(harness.log == ["data allowed", "closed 515 'so long é'"])
        }
        // Ended at every byte: closed if it's between two capsules, failed anywhere else.
        for end in 0..<capsules.count {
            var harness = try Self.established(Self.limited(), settings: Server.limits(5, 6, 7))
            harness.receive(Server.data(Array(capsules[..<end])), isEnd: true)
            #expect(harness.log.last == ([0, 7, 13].contains(end) ? "closed 0 ''" : "failed \(HTTP3ErrorCode.messageError)"), "\(end)")
        }
    }

    // MARK: - At random

    @Test(arguments: 0..<60 as Range<UInt64>) func random(seed: UInt64) throws { try SessionScript.run(seed: seed) }
    @Test(arguments: 0..<20 as Range<UInt64>) func hostile(seed: UInt64) throws { try SessionScript.runHostile(seed: seed) }
}
