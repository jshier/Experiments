import Bytes
import BytesTesting
import BytesTestSupport
import HTTP3
import HTTPBytes
import Testing

/// Extended CONNECT (RFC 9220), and the streams a server opens for WebTransport.
@Suite(.timeLimit(.minutes(1))) struct TunnelTests {
    private static func open(_ harness: inout ClientHarness, _ stream: UInt64 = 0, protocol name: String = "webtransport-h3", path: String = "/wt",
                             fields: [(String, String)] = []) throws(HTTP3OpenStreamError) {
        var store = HTTPFieldStore()
        for (name, value) in fields { try! store.append(name: Array(name.utf8).span.bytes, value: Array(value.utf8).span.bytes) }
        try harness.connection.openTunnel(HTTP3StreamID(stream), protocol: Array(name.utf8).span.bytes, scheme: Array("https".utf8).span.bytes,
                                          authority: Array("example.com".utf8).span.bytes, path: Array(path.utf8).span.bytes, fields: store)
    }

    private static func webTransportOptions() -> HTTP3ClientOptions {
        var options = HTTP3ClientOptions()
        options.receivesDatagrams = true
        options.acceptsWebTransportStreams = true
        options.additionalSettings = [HTTP3Setting(.webTransportEnabledDraft2, 1), HTTP3Setting(.webTransportInitialMaxData, 1 << 40)]
        return options
    }

    @Test func request() throws {
        var harness = ClientHarness()
        #expect(throws: HTTP3OpenStreamError.extendedConnectUnsupported) { try Self.open(&harness) }
        harness.receive([Server.opening(settings: [8: 1])])
        #expect(throws: HTTP3OpenStreamError.invalidRequest) { try Self.open(&harness, protocol: "a b") }
        #expect(throws: HTTP3OpenStreamError.invalidRequest) { try Self.open(&harness, path: "") }
        try Self.open(&harness, fields: [("Origin", "https://example.com")])
        harness.flush()
        #expect(harness.finished.isEmpty)
        var decoder = QPACKDecoder(maximumTableCapacity: 0)
        let request = try harness.sentRequest(HTTP3StreamID(0))
        #expect(try decodeSection(&decoder, request.section, stream: 0)?.map(\.description)
            == [(":method", "CONNECT"), (":protocol", "webtransport-h3"), (":scheme", "https"), (":authority", "example.com"), (":path", "/wt"),
                ("origin", "https://example.com")].map { Field(name: Array($0.0.utf8), value: Array($0.1.utf8)).description })
        harness.receive(.part(Server.headers([":status": "200"]), Server.data("capsules")))
        harness.endData()
        #expect(harness.log == ["0 200", "0 head -", "0 data capsules"])
    }

    /// Remembered settings allow requests in early data, but no other protocol, and say nothing of WebTransport.
    @Test func rememberedSettingsAllowNoTunnel() throws {
        var harness = ClientHarness(), settings = HTTP3Settings()
        settings.enableConnectProtocol = true
        settings.webTransport.enabled = 1
        harness.connection.rememberSettings(settings)
        #expect(harness.connection.peerSettings.webTransport.isSupported == false)
        #expect(throws: HTTP3OpenStreamError.extendedConnectUnsupported) { try Self.open(&harness) }
        harness.receive([Server.opening(settings: [8: 1])])
        try Self.open(&harness)
    }

    // MARK: - Settings

    @Test func settingsSent() throws {
        var harness = ClientHarness(options: Self.webTransportOptions())
        harness.flush()
        let control = try #require(harness.sent[ClientHarness.control])
        #expect(control == [0] + Server.settings([1: 4_096, 6: 300 << 10, 7: 100, 0x33: 1, 0x2B60_3742: 1, 0x2B61: 1 << 40]))
    }

    @Test func settingsReceived() {
        var harness = ClientHarness()
        harness.receive([Server.opening(settings: [8: 1, 0x33: 1, 0x20B8_933B: 1, 0x2C7C_F000: 2, 0xC671_706A: 3, 0x2B60_3742: 4, 0x2B61: 5, 0x2B64: 6, 0x2B65: 7])])
        let settings = harness.connection.peerSettings, webTransport = settings.webTransport
        #expect(settings.h3Datagram && settings.enableConnectProtocol && webTransport.isSupported)
        #expect([webTransport.enabled, webTransport.enabledDraft15, webTransport.maxSessions, webTransport.enabledDraft2, webTransport.initialMaxData,
                 webTransport.initialMaxStreamsUni, webTransport.initialMaxStreamsBidi] == [1, 2, 3, 4, 5, 6, 7])
        for id: UInt64 in [0x20B8_933B, 0x2C7C_F000, 0xC671_706A, 0x2B60_3742, 0x2B61, 0x2B64, 0x2B65] {
            var harness = ClientHarness()
            harness.receive([Server.opening(settings: [id: 1, 0x21: 9, id: 1])])
            #expect(harness.log == ["failed \(HTTP3ErrorCode.settingsError)"], "\(id) twice")
        }
    }

    // MARK: - The server's streams

    /// The session's identifier is read however it's cut, and the rest is the session's.
    @Test(arguments: [1, 2, 3, 5, .max]) func serverStreams(cut: Int) {
        for (stream, signal) in [(1, [0x40, 0x41]), (15, [0x40, 0x54])] as [(UInt64, [UInt8])] {
            for session: UInt64 in [0, 4, 256, 1 << 20, 1 << 40] {
                var harness = ClientHarness(options: Self.webTransportOptions())
                harness.receive([Server.opening()], cut: cut)
                harness.receive([Delivery(stream: stream, bytes: signal + varint(session) + Array("hello".utf8), isEnd: true)], cut: cut)
                #expect(harness.log == ["\(stream) of session \(session)"])
                #expect(harness.ofSessions[stream] == Array("hello".utf8))
            }
        }
    }

    @Test func aStreamThatIsNoSessions() {
        func log(_ delivery: Delivery, options: HTTP3ClientOptions = Self.webTransportOptions()) -> [String] {
            var harness = ClientHarness(options: options)
            harness.receive([Server.opening(), delivery])
            harness.endData()
            return harness.log
        }
        // A session is a stream of the client's that goes both ways.
        for session: UInt64 in [1, 2, 3, 5] {
            #expect(log(Delivery(stream: 1, bytes: [0x40, 0x41] + varint(session))) == ["failed \(HTTP3ErrorCode.idError)"])
            #expect(log(Delivery(stream: 15, bytes: [0x40, 0x54] + varint(session))) == ["failed \(HTTP3ErrorCode.idError)"])
        }
        // Something else first.
        #expect(log(Delivery(stream: 1, bytes: Server.data("x"))) == ["failed \(HTTP3ErrorCode.streamCreationError)"])
        // Cut off before it says whose it is.
        #expect(log(Delivery(stream: 1, bytes: [0x40], isEnd: true)) == ["1 stop \(HTTP3ErrorCode.streamCreationError)"])
        #expect(log(Delivery(stream: 1, bytes: [0x40, 0x41], isEnd: true)) == ["1 stop \(HTTP3ErrorCode.messageError)"])
        #expect(log(Delivery(stream: 15, bytes: [0x40], isEnd: true)) == [])
        // (Its other direction is this end's to reset, if there's a session or not; one that goes one way is over.)
        let rejected = "1 reset peer \(HTTP3ErrorCode.webTransportBufferedStreamRejected)"
        for beginning in [[], [0x40], [0x40, 0x41], [0x40, 0x41, 0x40]] as [[UInt8]] {
            #expect(log(Delivery(stream: 1, bytes: beginning, resetCode: 7)) == [rejected])
            #expect(log(Delivery(stream: 15, bytes: beginning.map { $0 == 0x41 ? 0x54 : $0 }, resetCode: 7)) == [])
        }
        // Not asked for: an error both ways, and nothing wanted one way.
        #expect(log(Delivery(stream: 1, bytes: [0x40, 0x41, 0]), options: HTTP3ClientOptions()) == ["failed \(HTTP3ErrorCode.streamCreationError)"])
        #expect(log(Delivery(stream: 15, bytes: [0x40, 0x54, 0]), options: HTTP3ClientOptions()) == ["15 stop \(HTTP3ErrorCode.streamCreationError)"])
    }

    /// What begins a session's stream is no frame, wherever else it is.
    @Test func theSignalAsAFrame() throws {
        let signal = varint(0x41) + varint(1) + [0]
        var harness = ClientHarness(options: Self.webTransportOptions())
        harness.receive([Server.opening(signal)])
        #expect(harness.log == ["failed \(HTTP3ErrorCode.frameUnexpected)"])
        for options in [Self.webTransportOptions(), HTTP3ClientOptions()] {
            var harness = ClientHarness(options: options)
            try harness.request()
            harness.receive([Server.opening()] + .response(Server.headers([":status": "200"]), signal))
            #expect(harness.log.last == (options.acceptsWebTransportStreams ? "failed \(HTTP3ErrorCode.frameUnexpected)" : "0 end"))
        }
    }

    /// Many at once whose first bytes haven't come: bounded; and none stays once it's a session's.
    @Test func manyStreams() {
        var harness = ClientHarness(options: Self.webTransportOptions())
        harness.receive([Server.opening()])
        for index in 0..<1_000 as Range<UInt64> { harness.receive([Delivery(stream: 1 + 4 * index, bytes: [0x40, 0x41, 0])]) }
        #expect(harness.log.count == 1_000 && harness.connection.failure == nil)
        harness.log = []
        // None before its first byte; 31 beside the control stream; then the next is refused, and the connection goes on.
        for index in 1_000..<1_100 as Range<UInt64> { harness.receive([Delivery(stream: 1 + 4 * index)]) }
        for index in 1_000..<1_031 as Range<UInt64> { harness.receive([Delivery(stream: 1 + 4 * index, bytes: [0x40])]) }
        #expect(harness.log == [])
        let rejected = HTTP3ErrorCode.webTransportBufferedStreamRejected
        harness.receive([Delivery(stream: 1 + 4 * 1_031, bytes: [0x40]), Delivery(stream: 15, bytes: [0x40, 0x54]), Delivery(stream: 19, bytes: [0x40])])
        #expect(harness.log == ["\(1 + 4 * 1_031) stop \(rejected)", "15 stop \(rejected)", "19 stop \(HTTP3ErrorCode.streamCreationError)"])
        // One that says all at once needs no place, and the connection's own have theirs.
        harness.log = []
        harness.receive([Delivery(stream: 23, bytes: [0x40, 0x54, 4]), Delivery(stream: 7, bytes: [2]), Delivery(stream: 11, bytes: [3])])
        harness.receive([Delivery(stream: 1 + 4 * 1_000, bytes: [0x41, 8])])
        #expect(harness.log == ["23 of session 4", "4001 of session 8"] && harness.connection.failure == nil)
        // A reset gives a place back.
        harness.log = []
        harness.receive([Delivery(stream: 1 + 4 * 1_001, resetCode: 7), Delivery(stream: 1 + 4 * 1_002, resetCode: 7), Delivery(stream: 1 + 4 * 1_003, resetCode: 7)])
        harness.receive([Delivery(stream: 27, bytes: [0x40]), Delivery(stream: 27, bytes: [0x54, 0])])
        #expect(harness.log.last == "27 of session 0")
    }

    /// Streams that were refused give their places up; and refusing isn't done without end.
    @Test func placesOfRefusedStreams() {
        var options = Self.webTransportOptions()
        options.maximumIdleFrameCount = 100
        var harness = ClientHarness(options: options)
        harness.receive([Server.opening()])
        for index in 1_000..<1_050 as Range<UInt64> { harness.receive([Delivery(stream: 3 + 4 * index, bytes: [0x21])]) }
        harness.log = []
        harness.receive([Delivery(stream: 1, bytes: [0x40]), Delivery(stream: 1, bytes: [0x41, 4])])
        #expect(harness.log == ["1 of session 4"])
        for index in 2_000..<2_100 as Range<UInt64> where harness.connection.failure == nil { harness.receive([Delivery(stream: 1 + 4 * index, bytes: [0x40])]) }
        #expect(harness.log.last == "failed \(HTTP3ErrorCode.excessiveLoad)")
    }

    /// The server may stop its own stream before anybody knows whose it is.
    @Test func stoppedBeforeItsSession() throws {
        for before in [[], [0x40], [0x40, 0x41]] as [[UInt8]] {
            var harness = ClientHarness(options: Self.webTransportOptions())
            harness.receive([Server.opening(), Delivery(stream: 1, bytes: before)])
            try harness.connection.didStopSending(HTTP3StreamID(1), code: HTTP3ErrorCode(rawValue: 77))
            harness.receive([Delivery(stream: 1, bytes: Array(([0x40, 0x41, 4] as [UInt8])[before.count...]))])
            #expect(harness.log == ["1 of session 4 stopped 0x4d"])
        }
    }

    // MARK: - What's not to come

    /// Nothing but DATA comes in an accepted CONNECT, extended or not (RFC 9114 §4.4); a refusal is a response, and may have trailers.
    @Test func noTrailers() throws {
        for isExtended in [true, false] {
            for (status, end) in [("200", "failed \(HTTP3ErrorCode.frameUnexpected)"), ("403", "0 end")] {
                var harness = ClientHarness()
                harness.receive([Server.opening(settings: [8: 1])])
                if isExtended { try Self.open(&harness) } else { try harness.request("CONNECT", endStream: false) }
                harness.receive(.response(Server.headers([":status": "\(status)"]), Server.data("abc"), Server.headers(["x": "y"])))
                #expect(harness.log.last == end)
            }
        }
    }

    /// Draft 17's WT_ENABLED is 0 or 1, whether or not this client takes WebTransport's streams.
    @Test func enabledIsABoolean() {
        for options in [Self.webTransportOptions(), HTTP3ClientOptions()] {
            for value: UInt64 in [0, 1, 2, 1 << 40] {
                var harness = ClientHarness(options: options)
                harness.receive([Server.opening(settings: [0x20B8_933B: value])])
                #expect(harness.log == (value > 1 ? ["failed \(HTTP3ErrorCode.settingsError)"] : []))
            }
        }
    }

    /// The protocol's name and `:protocol` count towards the server's limit on fields.
    @Test func fieldSectionLimit() throws {
        // `:method` CONNECT 7 + 7, `:protocol` websocket 9 + 9, `:scheme` https 7 + 5, `:authority` example.com 10 + 11, `:path` /chat 5 + 5, each and 32.
        let size: UInt64 = 75 + 5 * 32
        for limit in [size - 1, size] {
            var harness = ClientHarness()
            harness.receive([Server.opening(settings: [8: 1, 6: limit])])
            if limit == size { try Self.open(&harness, protocol: "websocket", path: "/chat") } else {
                #expect(throws: HTTP3OpenStreamError.fieldSectionTooLarge) { try Self.open(&harness, protocol: "websocket", path: "/chat") }
            }
        }
    }

    /// Time forgives frames of unknown types, one each tenth of a second, and saves nothing up.
    @Test func timeForgivesIdleFrames() {
        var options = HTTP3ClientOptions(), now = ContinuousClock.now
        options.maximumIdleFrameCount = 50
        let grease: [UInt8] = [0x21, 0]
        var harness = ClientHarness(options: options)
        harness.receive([Server.opening()])
        harness.connection.passTime(to: now)
        for tick in 1...1_000 {
            now += .milliseconds(70)
            harness.connection.passTime(to: now)
            if tick * 7 / 10 > (tick - 1) * 7 / 10 { harness.receive([Delivery(stream: 3, bytes: grease)]) }
        }
        #expect(harness.connection.failure == nil)
        harness.receive([Delivery(stream: 3, bytes: grease)])
        now += .seconds(86_400)
        harness.connection.passTime(to: now)
        harness.receive([Delivery(stream: 3, bytes: [[UInt8]](repeating: grease, count: 50).flatMap(\.self))])
        #expect(harness.connection.failure == nil)
        harness.receive([Delivery(stream: 3, bytes: grease)])
        #expect(harness.log == ["failed \(HTTP3ErrorCode.excessiveLoad)"])
    }

    /// Settings the server would end the connection for.
    @Test func settingsThatCannotBeSent() async {
        await #expect(processExitsWith: .failure) {
            var options = HTTP3ClientOptions()
            options.additionalSettings = [HTTP3Setting(.h3Datagram, 1)]
            _ = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10), options: options)
        }
        await #expect(processExitsWith: .failure) {
            var options = HTTP3ClientOptions()
            options.additionalSettings = [HTTP3Setting(.webTransportEnabled, 1), HTTP3Setting(.webTransportEnabled, 1)]
            _ = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10), options: options)
        }
        await #expect(processExitsWith: .failure) {
            var options = HTTP3ClientOptions()
            options.additionalSettings = [HTTP3Setting(HTTP3SettingID(rawValue: 4), 1)]
            _ = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10), options: options)
        }
    }

    // MARK: - Datagrams

    @Test func datagrams() throws {
        for stream in [0, 4, 252, 256, 65_532, 65_536, 1 << 32, (1 << 62) - 4] as [UInt64] {
            let id = HTTP3StreamID(stream), room = HTTP3Datagram.maximumHeaderByteCount
            let header = [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
                var output = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
                HTTP3Datagram.writeHeader(for: id, to: &output)
                count = output.byteCount
            }
            #expect(header == varint(stream / 4) && header.count == HTTP3Datagram.headerByteCount(for: id))
            for payload in [[], [1, 2, 3]] as [[UInt8]] {
                var read = HTTP3StreamID(1)
                let bytes = header + payload
                #expect(try [UInt8](copying: HTTP3Datagram.payload(of: bytes.span.bytes, stream: &read)) == payload)
                #expect(read == id)
            }
        }
        // Nothing, half an identifier, and one no stream has.
        for bytes in [[], [0x40], [0x80, 0, 0], [0xD0, 0, 0, 0, 0, 0, 0, 0]] as [[UInt8]] {
            var read = HTTP3StreamID(0)
            #expect(throws: HTTP3Error.connection(.datagramError)) { _ = try HTTP3Datagram.payload(of: bytes.span.bytes, stream: &read) }
        }
    }
}

/// Capsules (RFC 9297), however they're cut.
@Suite(.timeLimit(.minutes(1))) struct CapsuleTests {
    private static func capsule(_ type: UInt64, _ value: [UInt8]) -> [UInt8] { varint(type) + varint(UInt64(value.count)) + value }

    /// Types under 100 are wanted, up to ten bytes.
    private static func read(_ bytes: [UInt8], cut: Int, _ reader: inout HTTP3CapsuleReader) throws(HTTP3CapsuleError) -> [String] {
        var log: [String] = [], start = 0
        while start < bytes.count {
            let piece = Array(bytes[start..<min(bytes.count, start + cut)])
            start += piece.count
            var position = 0
            loop: while true {
                var consumed = 0
                switch try reader.next(in: piece.span.bytes.extracting(droppingFirst: position), consumed: &consumed, maximumByteCount: { $0.rawValue < 100 ? 10 : nil }) {
                case let .capsule(type, value): log.append("\(type.rawValue) \([UInt8](copying: value))")
                case .needsMore:
                    #expect(position + consumed == piece.count, "all of it is taken")
                    break loop
                }
                position += consumed
            }
        }
        return log
    }

    @Test func everyCut() throws {
        let bytes = Self.capsule(1, []) + Self.capsule(99, Array(1...10)) + Self.capsule(1 << 40, [UInt8](repeating: 0, count: 300)) + Self.capsule(2, [7])
            + Self.capsule(500, []) + Self.capsule(3, [8, 9])
        for cut in 1...bytes.count {
            var reader = HTTP3CapsuleReader()
            #expect(try Self.read(bytes, cut: cut, &reader) == ["1 []", "99 [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]", "2 [7]", "3 [8, 9]"], "cut every \(cut)")
            let isBetween = reader.isBetweenCapsules
            #expect(isBetween)
        }
    }

    @Test func lengths() throws {
        // By its length alone.
        var reader = HTTP3CapsuleReader()
        #expect(throws: HTTP3CapsuleError.tooLong(HTTP3CapsuleType(rawValue: 5))) { _ = try Self.read(varint(5) + varint(11), cut: .max, &reader) }
        // Its value isn't read as capsules, whatever it looks like.
        reader = HTTP3CapsuleReader()
        for _ in 0..<3 {
            #expect(throws: HTTP3CapsuleError.tooLong(HTTP3CapsuleType(rawValue: 5))) { _ = try Self.read([5, 11, 1, 2, 7, 7], cut: .max, &reader) }
            #expect(throws: HTTP3CapsuleError.tooLong(HTTP3CapsuleType(rawValue: 5))) { _ = try Self.read([1, 2, 7, 7], cut: .max, &reader) }
            let isBetween = reader.isBetweenCapsules
            #expect(!isBetween)
        }
        #expect(HTTP3CapsuleError.tooLong(HTTP3CapsuleType(rawValue: 5)).code == .messageError)
        // One nobody wants may be as long as there are numbers for.
        reader = HTTP3CapsuleReader()
        #expect(try Self.read(varint(100) + varint((1 << 62) - 1) + [UInt8](repeating: 1, count: 1_000), cut: 100, &reader) == [])
        let isBetween = reader.isBetweenCapsules
        #expect(!isBetween, "cut off")
    }

    @Test func cutOff() throws {
        let bytes = Self.capsule(1, [1, 2])
        for count in 0...bytes.count {
            var reader = HTTP3CapsuleReader()
            _ = try Self.read(Array(bytes[..<count]), cut: .max, &reader)
            let isBetween = reader.isBetweenCapsules
            #expect(isBetween == (count == 0 || count == bytes.count))
        }
    }
}
