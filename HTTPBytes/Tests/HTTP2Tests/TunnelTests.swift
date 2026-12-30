import Bytes
import BytesTesting
import HTTP2
import HTTPBytes
import Testing

/// Extended CONNECT (RFC 8441), the windows of its streams, and several streams' bodies at once.
@Suite(.timeLimit(.minutes(1))) struct TunnelTests {
    private static let allowed = frame(4, Server.setting(8, 1)) + Server.settingsAcknowledgment

    private static func open(_ harness: inout ClientHarness, protocol name: String = "websocket", authority: String = "example.com", path: String = "/chat",
                             fields: [(String, String)] = []) throws(HTTP2OpenStreamError) -> HTTP2StreamID {
        var store = HTTPFieldStore()
        for (name, value) in fields { try! store.append(name: Array(name.utf8).span.bytes, value: Array(value.utf8).span.bytes) }
        return try harness.connection.openTunnel(protocol: Array(name.utf8).span.bytes, scheme: Array("https".utf8).span.bytes,
                                                 authority: Array(authority.utf8).span.bytes, path: Array(path.utf8).span.bytes, fields: store)
    }

    @Test func request() throws {
        var options = HTTP2ClientOptions()
        options.tunnelWindowSize = options.streamWindowSize
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        harness.flush()
        harness.sent.removeAll()
        #expect(try Self.open(&harness, fields: [("Sec-WebSocket-Version", "13"), ("Upgrade", "websocket")]).rawValue == 1)
        harness.flush()
        let frames = try ClientHarness.frames(harness.sent)
        #expect(frames.count == 1 && frames[0].hasSuffix(" false true -"), "not the stream's end")
        var decoder = HPACKDecoder(), store = HTTPFieldStore()
        try decoder.decode(Array(harness.sent[9...]).span.bytes, into: &store)
        let fields = (0..<store.count).map { "\(ClientHarness.text(store.field(at: $0).name)): \(ClientHarness.text(store.field(at: $0).value))" }
        #expect(fields == [":method: CONNECT", ":protocol: websocket", ":scheme: https", ":authority: example.com", ":path: /chat", "sec-websocket-version: 13"])
    }

    /// The server has to allow it first.
    @Test func onlyWhenAllowed() throws {
        var harness = ClientHarness()
        #expect(throws: HTTP2OpenStreamError.extendedConnectUnsupported) { _ = try Self.open(&harness) }
        harness.receive(Server.preface)
        #expect(throws: HTTP2OpenStreamError.extendedConnectUnsupported) { _ = try Self.open(&harness) }
        harness.receive(frame(4, Server.setting(8, 1)))
        #expect(throws: HTTP2OpenStreamError.invalidRequest) { _ = try Self.open(&harness, protocol: "") }
        #expect(throws: HTTP2OpenStreamError.invalidRequest) { _ = try Self.open(&harness, protocol: "web socket") }
        #expect(throws: HTTP2OpenStreamError.invalidRequest) { _ = try Self.open(&harness, authority: "") }
        #expect(throws: HTTP2OpenStreamError.invalidRequest) { _ = try Self.open(&harness, path: "") }
        #expect(throws: HTTP2OpenStreamError.invalidRequest) { _ = try Self.open(&harness, path: "*") }
        #expect(throws: HTTP2OpenStreamError.invalidField(at: 0)) { _ = try Self.open(&harness, fields: [("host", "x")]) }
        #expect(try Self.open(&harness).rawValue == 1, "nothing was used up")
    }

    /// The protocol's name and `:protocol` count towards the server's limit on fields.
    @Test func fieldSectionLimit() throws {
        // `:method` CONNECT 7 + 7, `:protocol` websocket 9 + 9, `:scheme` https 7 + 5, `:authority` example.com 10 + 11, `:path` /chat 5 + 5, each and 32.
        let size: UInt32 = 75 + 5 * 32
        for limit in [size - 1, size] {
            var harness = ClientHarness()
            harness.receive(frame(4, Server.setting(8, 1) + Server.setting(6, limit)))
            if limit == size { _ = try Self.open(&harness) } else {
                #expect(throws: HTTP2OpenStreamError.headerListTooLarge) { _ = try Self.open(&harness) }
            }
        }
    }

    /// Data both ways once it's accepted; a refusal is a response with a body.
    @Test func answers() throws {
        var harness = ClientHarness()
        harness.receive(Self.allowed)
        _ = try Self.open(&harness)
        _ = try Self.open(&harness)
        harness.receive(Server.headers(1, [":status": "200"]) + Server.data(1, "abc") + Server.headers(3, [":status": "403", "content-length": "2"])
            + Server.data(3, end: true, "no") + Server.data(1, end: true, "d"))
        harness.endData()
        #expect(harness.log == ["1 200", "1 head -", "1 data abc", "3 403", "3 content-length: 2", "3 head 2", "3 data no", "3 end", "1 data d", "1 end"])
    }

    /// A tunnel's window opens with what's consumed, by halves, and not with what arrives; padding counts as consumed.
    @Test func windowFollowsTheReader() throws {
        var options = HTTP2ClientOptions()
        options.tunnelWindowSize = 1_000
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        let stream = try Self.open(&harness)
        harness.receive(Server.headers(1, [":status": "200"]))
        harness.flush()
        harness.sent.removeAll()
        harness.receive(Server.data(1, String(repeating: "a", count: 700)))
        #expect(harness.sent.isEmpty)
        harness.connection.didConsume(499, on: stream)
        harness.flush()
        #expect(harness.sent.isEmpty)
        harness.connection.didConsume(1, on: stream)
        harness.flush()
        #expect(try ClientHarness.frames(harness.sent) == ["WINDOW_UPDATE 1 500"])
        harness.sent.removeAll()
        // 300 left of the first window, and 500 more: all of it may come, a byte more may not.
        harness.receive(Server.data(1, String(repeating: "b", count: 600)) + Server.padded(String(repeating: "c", count: 100), padding: 99))
        #expect(harness.sent.isEmpty)
        harness.connection.didConsume(400, on: stream)
        harness.flush()
        #expect(try ClientHarness.frames(harness.sent) == ["WINDOW_UPDATE 1 500"], "400 and the padding's 100")
        harness.sent.removeAll()
        harness.receive(Server.data(1, String(repeating: "d", count: 501)))
        harness.endData()
        #expect(harness.log.last == "1 reset frame FLOW_CONTROL_ERROR")
        // Over: nothing to say of it.
        harness.connection.didConsume(10, on: stream)
        #expect(harness.connection.hasOutput == false)
    }

    /// So does an ordinary response's, if it's asked to, by a window of its own.
    @Test func responsesWindowFollowsTheReader() throws {
        var options = HTTP2ClientOptions()
        (options.opensWindowsOnArrival, options.streamWindowSize, options.tunnelWindowSize) = (false, 2_000, 1_000)
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        let first = try harness.request(), second = try harness.request(), tunnel = try Self.open(&harness), third = try harness.request()
        harness.receive(Server.headers(1, [":status": "200"]) + Server.headers(3, [":status": "200", "content-length": "1500"]) + Server.headers(5, [":status": "200"])
            + Server.headers(7, [":status": "200", "content-length": "3000"]))
        harness.flush()
        harness.sent.removeAll()
        harness.receive(Server.data(1, String(repeating: "a", count: 2_000)) + Server.data(3, String(repeating: "b", count: 1_100))
            + Server.data(5, String(repeating: "c", count: 1_000)) + Server.data(7, String(repeating: "d", count: 2_000)))
        #expect(harness.sent.isEmpty)
        harness.connection.didConsume(999, on: first)
        harness.connection.didConsume(499, on: tunnel)
        harness.connection.didConsume(999, on: third)
        // (What's left of its window covers the rest of it.)
        harness.connection.didConsume(1_100, on: second)
        harness.flush()
        #expect(harness.sent.isEmpty)
        harness.connection.didConsume(1, on: first)
        harness.connection.didConsume(1, on: tunnel)
        harness.connection.didConsume(1, on: third)
        harness.flush()
        #expect(try ClientHarness.frames(harness.sent) == ["WINDOW_UPDATE 1 1000", "WINDOW_UPDATE 5 500", "WINDOW_UPDATE 7 1000"])
        // More than there's room for ends the stream that got it, and no other.
        harness.receive(Server.data(1, String(repeating: "a", count: 1_001)) + Server.data(3, end: true, String(repeating: "b", count: 400))
            + Server.data(7, end: true, String(repeating: "d", count: 1_000)))
        harness.endData()
        #expect(harness.log.contains("1 reset frame FLOW_CONTROL_ERROR") && harness.log.contains("3 end") && harness.log.last == "7 end")
    }

    /// `count` pieces of a response come and are read, one each `time` nanoseconds.
    private static func read(_ harness: inout ClientHarness, _ stream: HTTP2StreamID, _ byteCount: Int, count: Int, every time: UInt64, now: inout UInt64) {
        for _ in 0..<count {
            now += time
            harness.receive(Server.data(stream.rawValue, String(repeating: "a", count: byteCount)))
            harness.connection.didConsume(byteCount, on: stream, now: now)
            harness.flush()
        }
    }

    private static func following() -> ClientHarness {
        var options = HTTP2ClientOptions()
        (options.opensWindowsOnArrival, options.windowsFollowPath, options.streamWindowSize) = (false, true, 1_000_000)
        return ClientHarness(options: options)
    }

    /// A long response has all of its window until its rate stands still, and then what a round trip brings and half as much again, which the SETTINGS measured. The next one has all of
    /// its window at first, whatever was found out.
    @Test func windowFollowsThePath() throws {
        var harness = Self.following(), now: UInt64 = 1_000_000_000
        #expect(harness.connection.wantsTime == true)
        harness.connection.measureRoundTrip(now: now)
        #expect(harness.connection.wantsTime == false)
        let first = try harness.request()
        harness.flush()
        #expect(try harness.sentFrames().first!.contains("4=1000000"))
        now += 100_000_000
        harness.receive(Server.preface + Server.headers([":status": "200"]))
        #expect(harness.connection.wantsTime == true)
        harness.connection.measureRoundTrip(now: now)
        harness.sent.removeAll()
        // 20,000 bytes in 10 ms are 200,000 in a round trip. It's measured from an eighth of the window on (140,000), and known 400 ms later (940,000): until then half a window is told of
        // as it always is.
        Self.read(&harness, first, 10_000, count: 94, every: 5_000_000, now: &now)
        #expect(try ClientHarness.frames(harness.sent) == ["PING false 1", "WINDOW_UPDATE 1 500000"])
        harness.sent.removeAll()
        // 300,000 are its target: it's told of 75,000 more once no more than 225,000 are outstanding.
        Self.read(&harness, first, 10_000, count: 50, every: 5_000_000, now: &now)
        let updates = try ClientHarness.frames(harness.sent)
        #expect(updates.allSatisfy { $0 == "WINDOW_UPDATE 1 80000" } && (2...3).contains(updates.count), "\(updates)")
        let second = try harness.request()
        harness.receive(Server.headers(3, [":status": "200"]))
        harness.sendsReplies = false
        // (No byte more than its window, and all of that.)
        for _ in 0..<100 { harness.receive(Server.data(3, String(repeating: "a", count: 10_000))) }
        harness.endData()
        #expect(harness.log.last == "3 data 1000000 bytes")
        harness.receive(Server.data(3, "a"))
        #expect(harness.log.last == "3 reset frame FLOW_CONTROL_ERROR" && harness.connection.failure == nil && second.rawValue == 3)
    }

    /// Without a time, or an answer to go by, a window is told of in halves; a PING that comes back sooner than the SETTINGS did counts, and an answer nobody asked for doesn't.
    @Test func roundTripsAreMeasured() throws {
        var harness = Self.following(), now: UInt64 = 1_000_000_000
        harness.connection.measureRoundTrip(now: now)
        let stream = try harness.request()
        harness.receive(Server.settings + Server.headers([":status": "200"]))
        harness.sent.removeAll()
        Self.read(&harness, stream, 10_000, count: 200, every: 5_000_000, now: &now)
        #expect(try ClientHarness.frames(harness.sent).filter { !$0.hasPrefix("SETTINGS") } == [String](repeating: "WINDOW_UPDATE 1 500000", count: 4))
        // The SETTINGS' answer took a second. Then a PING goes out, whose answer takes 100 ms.
        harness.receive(Server.settingsAcknowledgment)
        harness.connection.measureRoundTrip(now: now)
        harness.sent.removeAll()
        Self.read(&harness, stream, 10_000, count: 20, every: 5_000_000, now: &now)
        #expect(try ClientHarness.frames(harness.sent) == ["PING false 1"])
        #expect(harness.connection.wantsTime == true)
        harness.connection.measureRoundTrip(now: now)
        now += 100_000_000
        harness.receive(frame(6, flags: 1, [0, 0, 0, 0, 0, 0, 0, 1]))
        #expect(harness.connection.wantsTime == true)
        harness.connection.measureRoundTrip(now: now)
        harness.receive(frame(6, flags: 1, [0, 0, 0, 0, 0, 0, 0, 1]))
        #expect(harness.connection.wantsTime == false && harness.connection.failure == nil)
        harness.sent.removeAll()
        Self.read(&harness, stream, 10_000, count: 200, every: 5_000_000, now: &now)
        #expect(try ClientHarness.frames(harness.sent).last == "WINDOW_UPDATE 1 80000")
    }

    /// What's read of an ordinary response isn't the caller's to count.
    @Test func otherStreamsOpenAsBefore() throws {
        var harness = ClientHarness()
        let stream = try harness.request()
        harness.receive(Server.preface + Server.headers([":status": "200"]) + Server.data("abc"))
        harness.flush()
        harness.connection.didConsume(3, on: stream)
        #expect(harness.connection.hasOutput == false)
    }

    /// Frames of several streams wait together, each saying whose bytes it takes, however they're sent.
    @Test(arguments: [1, 2, 7, 13, 1_000]) func severalBodies(step: Int) throws {
        var harness = ClientHarness()
        harness.receive(Self.allowed)
        let streams = try (Self.open(&harness), Self.open(&harness), harness.request("POST", "/", endStream: false))
        harness.flush()
        harness.sent.removeAll()
        #expect(harness.connection.sendData(byteCount: 5, endStream: false, on: streams.0) == 5)
        #expect(harness.connection.sendData(byteCount: 3, endStream: true, on: streams.1) == 3)
        #expect(harness.connection.sendData(byteCount: 4, endStream: false, on: streams.2) == 4)
        #expect(harness.connection.sendData(byteCount: 2, endStream: true, on: streams.0) == 2)
        #expect(harness.connection.segmentCount == 4)
        var bodies: [UInt32: ArraySlice<UInt8>] = [1: Array("aaaaaAA".utf8)[...], 3: Array("bbb".utf8)[...], 5: Array("cccc".utf8)[...]]
        var sent: [UInt8] = [], total = 0
        func next(_ connection: borrowing HTTP2ClientConnection) -> [UInt8] {
            let segment = connection.segment(at: 0)
            return [UInt8](copying: segment.bytes) + (bodies[segment.stream.rawValue]?.prefix(segment.bodyByteCount) ?? [])
        }
        while harness.connection.hasOutput {
            let bytes = next(harness.connection), count = min(step, bytes.count)
            sent += bytes[..<count]
            total += harness.connection.didSend(count) { stream, count in bodies[stream.rawValue]!.removeFirst(count) }
        }
        #expect(total == 14 && bodies.values.allSatisfy(\.isEmpty))
        #expect(sent == Server.data(1, "aaaaa") + Server.data(3, end: true, "bbb") + Server.data(5, "cccc") + Server.data(1, end: true, "AA"))
    }

    /// A client that sends small messages for a day isn't taken for one that's flooded with the window updates they bring; one whose window opens a byte at a time is.
    @Test func windowUpdatesForSmallMessages() throws {
        var options = HTTP2ClientOptions()
        options.maximumIdleFrameCount = 50
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        let stream = try Self.open(&harness)
        harness.receive(Server.headers(1, [":status": "200"]))
        for _ in 0..<1_000 {
            #expect(harness.connection.sendData(byteCount: 4, endStream: false, on: stream) == 4)
            harness.flush([1, 2, 3, 4])
            harness.receive(Server.windowUpdate(0, 4) + Server.windowUpdate(1, 4) + Server.ping)
        }
        #expect(harness.connection.failure == nil)
        // The rest of the window, and then a byte at a time.
        while let count = harness.connection.sendData(byteCount: 1 << 20, endStream: false, on: stream), count > 0 { harness.flush([UInt8](repeating: 0, count: count)) }
        for _ in 0..<60 where harness.connection.failure == nil {
            harness.receive(Server.windowUpdate(0, 1) + Server.windowUpdate(1, 1))
            if harness.connection.sendData(byteCount: 1 << 20, endStream: false, on: stream) == 1 { harness.flush([0]) }
        }
        #expect(harness.log.last == "failed ENHANCE_YOUR_CALM")
    }

    // MARK: - The rest of a tunnel's life

    /// Nothing but DATA comes in an accepted CONNECT, extended or not (RFC 9113 §8.5); a refusal is a response, and may have trailers.
    @Test func noTrailers() throws {
        for isExtended in [true, false] {
            for (status, end) in [("200", "1 reset malformedMessage PROTOCOL_ERROR"), ("403", "1 end")] {
                var harness = ClientHarness()
                harness.receive(Self.allowed)
                if isExtended { _ = try Self.open(&harness) } else { try harness.request("CONNECT", endStream: false) }
                harness.receive(Server.headers(1, [":status": "\(status)"]) + Server.data(1, "abc") + Server.headers(1, end: true, ["x": "y"]))
                #expect(harness.log.last == end)
                #expect(harness.connection.failure == nil)
            }
        }
    }

    /// The first tunnel has the server start streams with a tunnel's window; those of the ordinary ones, open and to come, stay what they were.
    @Test func windowsOfBothKinds() throws {
        var options = HTTP2ClientOptions()
        options.streamWindowSize = 5_000
        options.tunnelWindowSize = 1_000
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        try harness.request()
        harness.receive(Server.headers(1, [":status": "200"]) + Server.data(1, String(repeating: "a", count: 2_000)))
        harness.sent.removeAll()
        _ = try Self.open(&harness)
        try harness.request()
        _ = try Self.open(&harness)
        harness.flush()
        #expect(try ClientHarness.frames(harness.sent).filter { !$0.hasPrefix("HEADERS") } == ["SETTINGS false 4=1000", "WINDOW_UPDATE 1 4000", "WINDOW_UPDATE 5 4000"])
        harness.receive(Server.settingsAcknowledgment + Server.headers(3, [":status": "200"]) + Server.headers(5, [":status": "200"]))
        // What the server goes by: 5,000 - 2,000 - 4,000 + 4,000 on the first, 1,000 on the tunnel, 1,000 + 4,000 on the other. No byte more.
        harness.sendsReplies = false
        harness.receive(Server.data(1, String(repeating: "a", count: 3_000)) + Server.data(3, String(repeating: "b", count: 1_000)) + Server.data(5, String(repeating: "c", count: 5_000)))
        harness.endData()
        #expect(harness.log.suffix(3) == ["1 data 3000 bytes", "3 data 1000 bytes", "5 data 5000 bytes"] && harness.connection.failure == nil)
        harness.receive(Server.data(3, "b"))
        #expect(harness.log.last == "3 reset frame FLOW_CONTROL_ERROR")
        // Two SETTINGS were sent, and two acknowledged.
        harness.receive(Server.settingsAcknowledgment)
        #expect(harness.log.last == "failed PROTOCOL_ERROR")
    }

    /// A tunnel's window that's the larger one is made up for by itself.
    @Test func largerTunnelWindow() throws {
        var options = HTTP2ClientOptions()
        options.streamWindowSize = 1_000
        options.tunnelWindowSize = 3_000
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        harness.sent.removeAll()
        _ = try Self.open(&harness)
        harness.flush()
        #expect(try ClientHarness.frames(harness.sent).suffix(1) == ["WINDOW_UPDATE 1 2000"])
        harness.receive(Server.headers(1, [":status": "200"]) + Server.data(1, String(repeating: "a", count: 3_000)) + Server.data(1, "a"))
        #expect(harness.log.last == "1 reset frame FLOW_CONTROL_ERROR")
    }

    /// Frames nobody began to send go with their stream, whoever ended it, and give the connection's window back; one that's begun is finished.
    @Test(arguments: [0, 1, 8, 9, 10, 16_393, 16_394], [true, false]) func framesOfAStreamThatIsOver(sentByteCount: Int, isCancelled: Bool) throws {
        var harness = ClientHarness()
        harness.receive(Self.allowed + frame(4, Server.setting(4, 1 << 20)))
        let (stream, other) = try (Self.open(&harness), Self.open(&harness))
        harness.flush()
        harness.sent.removeAll()
        harness.sendsReplies = false
        #expect(harness.connection.sendData(byteCount: 1 << 20, endStream: true, on: stream) == 65_535)
        harness.receive(Server.ping + Server.windowUpdate(0, 7))
        #expect(harness.connection.sendData(byteCount: 7, endStream: false, on: other) == 7)
        #expect(harness.connection.sendData(byteCount: 1, endStream: false, on: other) == 0)
        harness.receive(Server.ping)
        #expect(harness.connection.framedByteCount(on: stream) == 65_535 && harness.connection.framedByteCount(on: other) == 7)
        harness.sent += Array((Server.data(1, String(repeating: "\0", count: 16_384)) + frame(0, stream: 1, [UInt8](repeating: 0, count: 16_384)))[..<sentByteCount])
        harness.connection.didSend(sentByteCount)
        if isCancelled { harness.connection.cancel(stream) } else { harness.receive(Server.reset(1, 8)) }
        // The frame that's begun: of 16,384 bytes, 9 before them.
        let position = sentByteCount % 16_393, whole = sentByteCount / 16_393 * 16_384, left = position == 0 ? 0 : 16_384 - max(0, position - 9)
        #expect(harness.connection.framedByteCount(on: stream) == left)
        #expect(harness.flush([UInt8](repeating: 0, count: left) + Array("another".utf8)) == left + 7)
        #expect(try ClientHarness.frames(harness.sent) == [String](repeating: "DATA 1 16384 false 16384", count: whole / 16_384 + (left > 0 || position > 0 ? 1 : 0))
            + ["PING true 102030405060708", "DATA 3 7 false 7", "PING true 102030405060708"] + (isCancelled ? ["RST_STREAM 1 CANCEL"] : []))
        let used = whole + (position > 0 ? 16_384 : 0)
        #expect(harness.connection.sendData(byteCount: 1 << 20, endStream: false, on: other) == 65_535 - used, "what wasn't sent, in the connection's window again")
    }

    /// One stream's body doesn't fill the queue while another is open.
    @Test func oneStreamsShare() throws {
        var harness = ClientHarness()
        harness.receive(Self.allowed + frame(4, Server.setting(4, 1 << 20)) + Server.windowUpdate(0, 1 << 20))
        let first = try Self.open(&harness)
        #expect(harness.connection.sendData(byteCount: 1 << 20, endStream: false, on: first) == 16 * 16_384, "nobody else")
        harness.flush([UInt8](repeating: 0, count: 16 * 16_384))
        let others = try (0..<5).map { _ in try Self.open(&harness) }
        #expect(harness.connection.sendData(byteCount: 1 << 19, endStream: false, on: first) == 12 * 16_384)
        for other in others[..<4] {
            #expect(harness.connection.sendData(byteCount: 40_000, endStream: false, on: other) == 16_384)
            #expect(harness.connection.sendData(byteCount: 1, endStream: false, on: other) == 0)
        }
        #expect(harness.connection.sendData(byteCount: 1, endStream: false, on: others[4]) == 0, "no more than there are")
    }

    /// Time forgives pings, one each tenth of a second, and saves nothing up: a flood still ends it.
    @Test func timeForgivesPings() {
        var options = HTTP2ClientOptions(), now = ContinuousClock.now
        options.maximumIdleFrameCount = 50
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        harness.connection.passTime(to: now)
        for _ in 0..<1_000 {
            harness.receive(Server.ping)
            now += .milliseconds(50)
            harness.connection.passTime(to: now)
            harness.receive(Server.ping)
            now += .milliseconds(160)
            harness.connection.passTime(to: now)
        }
        #expect(harness.connection.failure == nil)
        // One each tenth of a second is forgiven however the calls lie.
        for tick in 1...1_000 {
            now += .milliseconds(70)
            harness.connection.passTime(to: now)
            if tick * 7 / 10 > (tick - 1) * 7 / 10 { harness.receive(Server.ping) }
        }
        #expect(harness.connection.failure == nil)
        harness.receive(Server.ping)
        now += .seconds(86_400 * 365)
        harness.connection.passTime(to: now)
        harness.connection.passTime(to: now - .seconds(5))
        for _ in 0..<50 { harness.receive(Server.ping) }
        #expect(harness.connection.failure == nil)
        harness.receive(Server.ping)
        #expect(harness.log == ["failed ENHANCE_YOUR_CALM"])
    }

    /// Nothing comes of a connection that failed, not even data that's in order.
    @Test func nothingAfterFailure() throws {
        var harness = ClientHarness()
        harness.receive(Self.allowed)
        _ = try Self.open(&harness)
        harness.receive(Server.headers(1, [":status": "200"]) + Server.data(1, "abc") + frame(4, Server.setting(2, 1)))
        #expect(harness.log.last == "failed PROTOCOL_ERROR")
        let data = Server.data(1, "def")
        var consumed = 0
        #expect(throws: HTTP2Error.connection(.protocolError)) { _ = try harness.connection.next(in: data.span.bytes, consumed: &consumed) }
    }

    /// After the response's end there's no window to open.
    @Test func consumedAfterTheEnd() throws {
        var options = HTTP2ClientOptions()
        options.tunnelWindowSize = 1_000
        var harness = ClientHarness(options: options)
        harness.receive(Self.allowed)
        let stream = try Self.open(&harness)
        harness.receive(Server.headers(1, [":status": "200"]) + Server.data(1, end: true, String(repeating: "a", count: 800)))
        #expect(harness.log.last == "1 end" && harness.connection.streamCount == 1)
        harness.connection.didConsume(800, on: stream)
        #expect(harness.connection.hasOutput == false)
    }

    /// Random servers and callers that keep the rules: nothing traps or fails, windows are kept both ways, and each body arrives in order.
    @Test(arguments: 0..<60 as Range<UInt64>) func randomTunnels(seed: UInt64) throws { try TunnelScript.run(seed: seed) }
}

@Suite(.bulk) struct TunnelBulkTests {
    @Test(arguments: 0..<16 as Range<UInt64>) func randomTunnels(seed: UInt64) throws {
        for seed in 1_000 + seed * 1_000..<1_300 + seed * 1_000 { try TunnelScript.run(seed: seed) }
    }
}
