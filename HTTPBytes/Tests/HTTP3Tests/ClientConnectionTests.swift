import Bytes
import BytesTesting
import BytesTestSupport
import HTTP3
import HTTPBytes
import Testing

@Suite struct ClientConnectionTests {
    // MARK: - The opening

    /// The request goes along with the settings, before the server has said anything.
    @Test func firstRequestGoesWithTheOpening() throws {
        var harness = ClientHarness()
        let stream = try harness.request("GET", "/a?b", fields: [("X-Thing", "1"), ("Connection", "close"), ("te", "trailers"), ("user-agent", "x")])
        harness.flush()
        #expect(harness.sent[ClientHarness.encoder] == [2] && harness.sent[ClientHarness.decoder] == [3])
        let control = try #require(harness.sent[ClientHarness.control])
        #expect(control.first == 0)
        var parser = HTTP3FrameParser(streamKind: .control, role: .server), consumed = 0, settings = HTTP3Settings()
        guard case let .settings(payload) = try parser.next(in: control.span.bytes.extracting(1...), consumed: &consumed) else {
            Issue.record("no settings")
            return
        }
        try payload.apply(to: &settings)
        #expect(consumed == control.count - 1)
        #expect(settings.qpackMaxTableCapacity == 4_096 && settings.qpackBlockedStreams == 100 && settings.maxFieldSectionSize == 300 << 10)
        // Pseudo-header fields first, names lowercase, nothing connection-specific, no table.
        #expect(harness.finished == [stream.rawValue])
        var decoder = QPACKDecoder(maximumTableCapacity: 0)
        let request = try harness.sentRequest(stream)
        #expect(request.frameCount == 1)
        #expect(try decodeSection(&decoder, request.section, stream: 0)?.map(\.description)
            == [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/a?b"), ("x-thing", "1"), ("te", "trailers"), ("user-agent", "x")]
            .map { Field(name: Array($0.0.utf8), value: Array($0.1.utf8)).description })
    }

    /// A request with credentials is cleared once it's sent, and any other stays until something else takes its place.
    @Test(arguments: [true, false]) func sentCredentials(areFlagged: Bool) throws {
        var harness = ClientHarness(), fields = HTTPFieldStore()
        // (The settings, and QPACK's streams, go first.)
        harness.flush()
        try fields.append(.authorization, value: Array("Bearer secret".utf8).span.bytes, flags: areFlagged ? HTTPFieldStore.neverIndexed : 0)
        let stream = HTTP3StreamID(0)
        try harness.connection.openStream(
            stream, method: Array("GET".utf8).span.bytes, scheme: Array("https".utf8).span.bytes, authority: Array("h".utf8).span.bytes,
            path: Array("/".utf8).span.bytes, fields: fields, endStream: true
        )
        // (An address that outlives its span: the connection keeps its memory.)
        let secret = harness.connection.nextSegment!.bytes.withUnsafeBytes { $0 }
        #expect(secret.count > 10 && secret.contains { $0 != 0 })
        harness.connection.didSend(secret.count, on: stream)
        #expect(secret.allSatisfy { $0 == 0 } == areFlagged)
    }

    // MARK: - Exchanges, however they arrive

    struct Exchange: Sendable, CustomTestStringConvertible {
        let name: String
        var requests = ["GET"]
        let input: [Delivery]
        let log: [String]
        var testDescription: String { name }
    }

    static let grease = h3frame(0x21, [1, 2, 3])

    static let exchanges: [Exchange] = [
        Exchange(name: "a response", input: [Server.opening()] + .response(Server.headers([":status": "200", "content-length": "5", "x": "y"]), Server.data("hello")),
                 log: ["0 200", "0 content-length: 5", "0 x: y", "0 head 5", "0 data hello", "0 end"]),
        Exchange(name: "before the settings", input: .response(Server.headers([":status": "404"])) + [Server.opening()], log: ["0 404", "0 head -", "0 end"]),
        Exchange(name: "HEAD", requests: ["HEAD"], input: .response(Server.headers([":status": "200", "content-length": "5"])),
                 log: ["0 200", "0 content-length: 5", "0 head 0", "0 end"]),
        Exchange(name: "304 with a length, and empty data", input: .response(Server.headers([":status": "304", "content-length": "5"]), Server.data("")),
                 log: ["0 304", "0 content-length: 5", "0 head 0", "0 end"]),
        Exchange(name: "CONNECT ignores content-length", requests: ["CONNECT"],
                 input: .response(Server.headers([":status": "200", "content-length": "1"]), Server.data("tunnel")),
                 log: ["0 200", "0 content-length: 1", "0 head -", "0 data tunnel", "0 end"]),
        Exchange(name: "interim, split data, unknown frames, trailers",
                 input: .response(grease, Server.headers([":status": "103", "link": "a"]), Server.headers([":status": "100"]), h3frame(0x40, []),
                                  Server.headers([":status": "200"]), Server.data("hel"), grease, Server.data(""), Server.data("lo"), Server.headers(["checksum": "1"]), grease),
                 log: ["0 103", "0 link: a", "0 head interim -", "0 100", "0 head interim -", "0 200", "0 head -", "0 data hello", "0 trailers",
                       "0 checksum: 1", "0 end"]),
        Exchange(name: "a length in more bytes than it needs", input: .response(Server.headers([":status": "200"]), [0x40, 0, 0xC0, 0, 0, 0, 0, 0, 0, 2, 0x61, 0x62]),
                 log: ["0 200", "0 head -", "0 data ab", "0 end"]),
        Exchange(name: "two streams interleaved", requests: ["GET", "GET"], input: [
            Delivery(stream: 4, bytes: Server.headers([":status": "200"]) + Server.data("b")),
            Delivery(stream: 0, bytes: Array(Server.headers([":status": "201"])[..<9])),
            Delivery(stream: 4, bytes: Array(Server.data("bb")[..<3])),
            Delivery(stream: 0, bytes: Server.headers([":status": "201"])[9...] + Server.data("aaa")),
            Delivery(stream: 4, bytes: Array(Server.data("bb")[3...]), isEnd: true), Delivery(stream: 0, isEnd: true),
        ], log: ["4 200", "4 head -", "4 data bb", "0 201", "0 head -", "0 data aaa", "4 data b", "4 end", "0 end"]),
        Exchange(name: "the server's other streams", input: [
            Server.opening(grease + h3frame(0x21, []), settings: [1: 0, 0x21: 9, 7: 5, 6: 1_000]), Delivery(stream: 7, bytes: [2]), Delivery(stream: 11, bytes: [3]),
            Delivery(stream: 15, bytes: [0x40, 0x21, 1, 2, 3]), Delivery(stream: 19, isEnd: true), Delivery(stream: 23, bytes: [0x40], isEnd: true),
            Delivery(stream: 27, bytes: [0x54]),
        ] + .response(Server.headers([":status": "200"])), log: ["15 stop 0x103", "0 200", "0 head -", "0 end"]),
        Exchange(name: "GOAWAY refuses the requests from its first", requests: ["GET", "GET", "GET"],
                 input: [Server.opening(Server.goaway((1 << 62) - 4) + Server.goaway(4))] + .response(Server.headers([":status": "200"])),
                 log: ["going away 4611686018427387900", "going away 4", "4 reset goingAway 0x10c unprocessed", "8 reset goingAway 0x10c unprocessed",
                       "0 200", "0 head -", "0 end"]),
        Exchange(name: "resets", requests: ["GET", "GET", "GET"],
                 input: [Delivery(stream: 0, resetCode: 0x10B), Delivery(stream: 4, bytes: Server.headers([":status": "200"]) + Server.data("a"), resetCode: 0x102),
                         Delivery(stream: 8, bytes: Server.headers([":status": "200"]), isEnd: true)],
                 log: ["0 reset peer 0x10b unprocessed", "4 200", "4 head -", "4 data a", "4 reset peer 0x102", "8 200", "8 head -", "8 end"]),
        Exchange(name: "a malformed response, its rest ignored, then another", requests: ["GET", "GET"],
                 input: .response(Server.headers([":status": "200", "Upper": "1", "z": "1"]), Server.data("ignored"))
                     + [Delivery(stream: 4, bytes: Server.headers([":status": "200"]), isEnd: true)],
                 log: ["0 200", "0 reset malformedFields(HTTPBytes.HTTPFieldSectionError.invalidName) 0x10e", "4 200", "4 head -", "4 end"]),
        // Insertion of `a: bcd` at capacity 100, after the section that needs it; another response goes past it.
        Exchange(name: "a blocked response", requests: ["GET", "GET"],
                 input: [Server.opening()] + .response(h3frame(1, [2, 0, 0xD9, 0x80]), Server.data("hello")) + [
                     Delivery(stream: 4, bytes: Server.headers([":status": "200"]), isEnd: true),
                     Delivery(stream: 7, bytes: [2, 0x3F, 0x45, 0x41, 0x61, 0x03, 0x62, 0x63, 0x64]),
                 ], log: ["4 200", "4 head -", "4 end", "0 200", "0 a: bcd", "0 head -", "0 data hello", "0 end"]),
        Exchange(name: "a connection error", input: .part(Server.headers([":status": "200"]), Server.data("abc"), h3frame(4, [])),
                 log: ["0 200", "0 head -", "0 data abc", "failed 0x105"]),
    ]

    static func run(_ exchange: Exchange, cut: Int, endsAlone: Bool, releases: Bool = false) throws -> [String] {
        var harness = ClientHarness()
        harness.releases = releases
        for method in exchange.requests { try harness.request(method) }
        harness.flush()
        harness.receive(exchange.input, cut: cut, endsAlone: endsAlone)
        harness.endData()
        harness.flush()
        return harness.log
    }

    @Test(arguments: exchanges) func exchange(_ exchange: Exchange) throws {
        for cut in [Int.max] + Array(1...20) {
            for endsAlone in [false, true] {
                #expect(try Self.run(exchange, cut: cut, endsAlone: endsAlone) == exchange.log, "cut every \(cut)")
            }
        }
        // Each delivery in two pieces, at every byte.
        for index in exchange.input.indices {
            let whole = exchange.input[index]
            guard whole.bytes.count > 1 else { continue }
            for cut in 1..<whole.bytes.count {
                var input = exchange.input, rest = whole
                rest.bytes = Array(whole.bytes[cut...])
                input[index] = Delivery(stream: whole.stream, bytes: Array(whole.bytes[..<cut]))
                input.insert(rest, at: index + 1)
                #expect(try Self.run(Exchange(name: exchange.name, requests: exchange.requests, input: input, log: []), cut: .max, endsAlone: false) == exchange.log,
                        "\(whole.stream) cut at \(cut)")
            }
        }
    }

    /// A request from strings is the one from their bytes.
    @Test func requestFromStrings() throws {
        var harness = ClientHarness(), other = ClientHarness(), fields = HTTPFieldStore()
        try fields.append(name: "accept", value: "*/*")
        try harness.connection.openStream(HTTP3StreamID(0), method: "GET", scheme: "https", authority: "example.com", path: "/a", fields: fields, endStream: true)
        try other.request("GET", "/a", fields: [("accept", "*/*")])
        harness.flush()
        other.flush()
        #expect(harness.sent == other.sent)
    }

    /// Memory that's given back between any two events changes none of them.
    @Test(arguments: exchanges) func releasingMemory(_ exchange: Exchange) throws {
        for cut in [Int.max, 1, 7, 100] {
            #expect(try Self.run(exchange, cut: cut, endsAlone: false, releases: true) == exchange.log, "cut every \(cut)")
        }
    }

    /// The server fills its table while the connection is idle, with a string that's compressed: the next response has it.
    @Test func insertionAfterReleasingMemory() throws {
        var options = HTTP3ClientOptions()
        options.tableCapacity = 4_096
        var harness = ClientHarness(options: options)
        harness.releases = true
        // Capacity 4,096, and `x-h: www.example.com` (RFC 7541, C.4.1).
        let insertion = [0x43] + Array("x-h".utf8) + [0x8C, 0xF1, 0xE3, 0xC2, 0xE5, 0xF2, 0x3A, 0x6B, 0xA0, 0xAB, 0x90, 0xF4, 0xFF]
        harness.receive([Server.opening(), Delivery(stream: Server.encoder, bytes: [2, 0x3F, 0xE1, 0x1F] + insertion)])
        try harness.request()
        harness.flush()
        // The first entry, in a section that needs it.
        harness.receive(.response(h3frame(1, [2, 0, 0xD9, 0x80])))
        #expect(harness.log == ["0 200", "0 x-h: www.example.com", "0 head -", "0 end"])
    }

    /// Bursts of requests with long heads, both ways, among which some stay open: each gets its own, whatever is given back meanwhile.
    @Test(arguments: 0..<4) func releasingMemoryAfterBursts(seed: UInt64) throws {
        var harness = ClientHarness(), random = SplitMix64(seed: seed), open: [UInt64] = []
        harness.releases = true
        let long = String(repeating: "v", count: 6_000), answer = String(repeating: "w", count: 120)
        for round in 0..<4 {
            for _ in 0..<40 { try open.append(harness.request(fields: [("x-long", long)]).rawValue) }
            harness.flush()
            harness.log = []
            var order = open.shuffled(using: &random)
            // (One of each burst stays, to the last round.)
            let kept = round == 3 ? 0 : round + 1
            open = Array(order[..<kept])
            order.removeFirst(kept)
            // `www.example.com` is compressed (RFC 7541, C.4.1).
            let more = [0x23] + Array("x-h".utf8) + [0x8C, 0xF1, 0xE3, 0xC2, 0xE5, 0xF2, 0x3A, 0x6B, 0xA0, 0xAB, 0x90, 0xF4, 0xFF]
            // Their sections, each longer than what's kept, come in turn, in two pieces.
            var rest: [UInt64: [UInt8]] = [:]
            for id in order {
                let section = Server.section([":status": "200", "x-id": "\(id)"]) + more + (0..<50).flatMap { Server.section(["x-\($0)": answer]).dropFirst(2) }
                let bytes = h3frame(1, section) + Server.data("\(id)"), cut = Int(random.next() % UInt64(bytes.count))
                harness.receive([Delivery(stream: id, bytes: Array(bytes[..<cut]))])
                rest[id] = Array(bytes[cut...])
            }
            for id in order { harness.receive([Delivery(stream: id, bytes: rest[id]!, isEnd: true)]) }
            harness.endData()
            for id in order {
                #expect(["x-id: \(id)", "x-h: www.example.com", "x-49: \(answer)", "data \(id)", "end"].allSatisfy { harness.log.contains("\(id) \($0)") })
            }
            #expect(harness.connection.streamCount == open.count && harness.connection.failure == nil)
        }
        harness.connection.releaseMemory()
        #expect(harness.connection.placeCount == 8)
    }

    /// Every stream's bytes in small pieces, in any order between streams: each stream's events are the same.
    @Test(arguments: 0..<20) func interleavedStreams(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        for exchange in Self.exchanges where !exchange.name.contains("GOAWAY") && !exchange.name.contains("connection error") {
            var queues: [UInt64: [Delivery]] = [:]
            for delivery in exchange.input {
                for (index, byte) in delivery.bytes.enumerated() {
                    queues[delivery.stream, default: []].append(Delivery(stream: delivery.stream, bytes: [byte], isEnd: delivery.isEnd && index == delivery.bytes.count - 1))
                }
                if delivery.bytes.isEmpty || delivery.resetCode != nil {
                    queues[delivery.stream, default: []].append(Delivery(stream: delivery.stream, isEnd: delivery.isEnd, resetCode: delivery.resetCode))
                }
            }
            var input: [Delivery] = []
            while let stream = queues.keys.sorted().randomElement(using: &random) {
                let count = min(Int.random(in: 1...5, using: &random), queues[stream]!.count)
                input += queues[stream]![..<count]
                queues[stream]!.removeFirst(count)
                if queues[stream]!.isEmpty { queues[stream] = nil }
            }
            var harness = ClientHarness()
            for method in exchange.requests { try harness.request(method) }
            harness.receive(input)
            harness.endData()
            // Data of one stream is cut up by the others' events.
            func lines(_ log: [String], _ stream: String) -> [String] {
                log.filter { $0.hasPrefix(stream + " ") }.reduce(into: []) { lines, line in
                    let data = stream + " data "
                    if line.hasPrefix(data), let last = lines.last, last.hasPrefix(data) { lines[lines.count - 1] += line.dropFirst(data.count) } else { lines.append(line) }
                }
            }
            for stream in ["0", "4", "8", "15"] { #expect(lines(harness.log, stream) == lines(exchange.log, stream), "\(exchange.name)") }
        }
    }

    /// Whole frames of many streams, in turn, backwards, and in no order, some of the streams ended on the way: each gets its own.
    @Test(arguments: 0..<4) func streamsTakingTurns(seed: UInt64) throws {
        var harness = ClientHarness(), random = SplitMix64(seed: seed)
        var open: [UInt64] = [], texts: [UInt64: String] = [:], order: [UInt64] = []
        for index in 0..<9 {
            try harness.request("GET", "/\(index)")
            let id = UInt64(4 * index)
            open.append(id)
            harness.receive([Delivery(stream: id, bytes: Server.headers([":status": "200"]))])
        }
        harness.flush()
        harness.log = []
        for round in 0..<40 {
            order = switch seed {
            case 0: open
            case 1: open.reversed()
            default: open.shuffled(using: &random)
            }
            for id in order {
                texts[id, default: ""] += "\(id)-\(round),"
                harness.receive([Delivery(stream: id, bytes: Server.data("\(id)-\(round),"))])
            }
            if round % 5 == 4, let id = open.randomElement(using: &random) {
                open.removeAll { $0 == id }
                harness.receive([Delivery(stream: id, isEnd: true)])
            }
        }
        harness.endData()
        for (id, text) in texts {
            let data = "\(id) data "
            #expect(harness.log.filter { $0.hasPrefix(data) }.map { $0.dropFirst(data.count) }.joined() == text)
        }
        #expect(harness.log.count { $0.hasSuffix(" end") } == 8 && harness.connection.streamCount == 1)
    }

    // MARK: - Rules

    struct Violation: Sendable, CustomTestStringConvertible {
        let rule: String
        let input: [Delivery]
        /// The last event.
        let result: String
        var testDescription: String { rule }

        init(_ rule: String, _ input: [Delivery], _ result: String) {
            self.rule = rule
            self.input = input
            self.result = result
        }
    }

    static let ok = Server.headers([":status": "200"])
    static let malformed = "0 reset malformedMessage 0x10e"
    static func malformed(_ error: HTTP3FieldError) -> String { "0 reset \(HTTP3StreamReset.Cause.malformedFields(error)) 0x10e" }
    static func control(_ bytes: [UInt8]) -> [Delivery] { [Delivery(stream: 3, bytes: [0] + bytes)] }
    static func encoder(_ bytes: [UInt8]) -> [Delivery] { [Delivery(stream: 7, bytes: [2] + bytes)] }
    static func decoder(_ bytes: [UInt8]) -> [Delivery] { [Delivery(stream: 11, bytes: [3] + bytes)] }

    /// Each with streams 0 (GET) and 4 open.
    static let violations: [Violation] = [
        // The control stream (RFC 9114 §6.2.1, §7.2).
        Violation("no SETTINGS first", control(Server.goaway(0)), "failed 0x10a"),
        Violation("an unknown frame before SETTINGS", control(grease), "failed 0x10a"),
        Violation("SETTINGS twice", control(Server.settings() + Server.settings()), "failed 0x105"),
        Violation("DATA on the control stream", control(Server.settings() + Server.data("a")), "failed 0x105"),
        Violation("HEADERS on the control stream", control(Server.settings() + ok), "failed 0x105"),
        Violation("PUSH_PROMISE on the control stream", control(Server.settings() + h3frame(5, [0, 0, 0])), "failed 0x105"),
        Violation("MAX_PUSH_ID from a server", control(Server.settings() + h3frame(0xD, [0])), "failed 0x105"),
        Violation("PRIORITY_UPDATE from a server", control(Server.settings() + h3frame(0xF0700, [0])), "failed 0x105"),
        Violation("HTTP/2's PING", control(Server.settings() + h3frame(6, [])), "failed 0x105"),
        Violation("CANCEL_PUSH", control(Server.settings() + h3frame(3, [0])), "failed 0x108"),
        Violation("a setting twice", control(Server.settings([1: 0, 1: 0])), "failed 0x109"),
        Violation("HTTP/2's ENABLE_PUSH", control(Server.settings([2: 0])), "failed 0x109"),
        Violation("HTTP/2's INITIAL_WINDOW_SIZE", control(Server.settings([4: 100])), "failed 0x109"),
        Violation("a flag of 2", control(Server.settings([8: 2])), "failed 0x109"),
        Violation("SETTINGS cut short", control(h3frame(4, [1])), "failed 0x106"),
        Violation("SETTINGS past any use", control([4] + varint(1 << 20)), "failed 0x107"),
        Violation("GOAWAY with no stream", control(Server.settings() + h3frame(7, [])), "failed 0x106"),
        Violation("GOAWAY with more", control(Server.settings() + h3frame(7, [0, 0])), "failed 0x106"),
        Violation("GOAWAY of a server's stream", control(Server.settings() + Server.goaway(3)), "failed 0x108"),
        Violation("GOAWAY going up", control(Server.settings() + Server.goaway(8) + Server.goaway(12)), "failed 0x108"),
        Violation("the control stream ended", [Delivery(stream: 3, bytes: [0] + Server.settings(), isEnd: true)], "failed 0x104"),
        Violation("the control stream ended in a frame", [Delivery(stream: 3, bytes: [0, 4], isEnd: true)], "failed 0x104"),
        Violation("the control stream reset", [Delivery(stream: 3, bytes: [0] + Server.settings(), resetCode: 0)], "failed 0x104"),
        // The others (§4.6, §6).
        Violation("two control streams", [Server.opening(), Delivery(stream: 15, bytes: [0])], "failed 0x103"),
        Violation("two encoder streams", encoder([]) + [Delivery(stream: 15, bytes: [2])], "failed 0x103"),
        Violation("two decoder streams", decoder([]) + [Delivery(stream: 15, bytes: [3])], "failed 0x103"),
        Violation("a push stream", [Delivery(stream: 15, bytes: [1])], "failed 0x108"),
        Violation("a bidirectional stream", [Delivery(stream: 1, bytes: [0])], "failed 0x103"),
        Violation("the encoder stream ended", [Delivery(stream: 7, bytes: [2], isEnd: true)], "failed 0x104"),
        Violation("the encoder stream reset", [Delivery(stream: 7, bytes: [2], resetCode: 0)], "failed 0x104"),
        Violation("the decoder stream ended", [Delivery(stream: 11, bytes: [3], isEnd: true)], "failed 0x104"),
        // QPACK (RFC 9204 §2.2.3, §4.3, §4.4).
        Violation("a table too large", encoder([0x3F, 0xE2, 0x1F]), "failed 0x201"),
        Violation("an insertion with no table", encoder([0x41, 0x61, 0x01, 0x62]), "failed 0x201"),
        Violation("a duplicate of nothing", encoder([0x3F, 0x45, 0]), "failed 0x201"),
        Violation("an instruction without end", encoder([0x3F, 0x45, 0x5F] + varintPrefixed(20_000) + [UInt8](repeating: 0x61, count: 20_000)), "failed 0x201"),
        Violation("an acknowledgment of nothing", decoder([0x80]), "failed 0x202"),
        Violation("an increment of nothing", decoder([0x01]), "failed 0x202"),
        Violation("an empty section", .part(h3frame(1, [])), "failed 0x200"),
        Violation("a section cut short", .part(h3frame(1, [0, 0, 0xD9, 0x51])), "failed 0x200"),
        Violation("a static entry there isn't", .part(h3frame(1, [0, 0, 0xFF, 0x24])), "failed 0x200"),
        Violation("a dynamic entry there isn't", .part(h3frame(1, [0, 0, 0x80])), "failed 0x200"),
        // Request streams (§4.1, §7).
        Violation("DATA before the head", .part(Server.data("a")), "failed 0x105"),
        Violation("DATA after an interim head", .part(Server.headers([":status": "100"]), Server.data("a")), "failed 0x105"),
        Violation("DATA after trailers", .part(ok, Server.headers(["a": "b"]), Server.data("a")), "failed 0x105"),
        Violation("trailers twice", .part(ok, Server.headers(["a": "b"]), Server.headers(["a": "b"])), "failed 0x105"),
        Violation("SETTINGS on a request stream", .part(Server.settings()), "failed 0x105"),
        Violation("GOAWAY on a request stream", .part(ok, Server.goaway(0)), "failed 0x105"),
        Violation("HTTP/2's WINDOW_UPDATE", .part(ok, h3frame(8, [0, 0, 0, 1])), "failed 0x105"),
        Violation("PUSH_PROMISE", .part(h3frame(5, [0, 0, 0])), "failed 0x108"),
        Violation("an end in a frame's header", .response(ok, [0]), "failed 0x106"),
        Violation("an end in DATA", .response(ok, [0, 3, 0x61]), "failed 0x106"),
        Violation("an end before DATA's payload", .response(ok, [0, 3]), "failed 0x106"),
        Violation("an end in HEADERS", .response([1, 9, 0]), "failed 0x106"),
        Violation("an end in an unknown frame", .response(ok, [0x21, 3, 0]), "failed 0x106"),
        // Stream errors (§4.1.2, §4.2, §4.3).
        Violation("nothing", .response([]), malformed),
        Violation("interim responses only", .response(Server.headers([":status": "100"])), malformed),
        Violation("101", .part(Server.headers([":status": "101"])), malformed),
        Violation("trailers with a pseudo-header field", .part(ok, Server.headers([":status": "200"])), malformed(.invalidPseudoHeader)),
        Violation("no :status", .part(Server.headers(["a": "b"])), malformed(.missingPseudoHeader)),
        Violation("no fields", .part(Server.headers([:])), malformed(.missingPseudoHeader)),
        Violation(":status after a field", .part(Server.headers(["a": "b", ":status": "200"])), malformed(.missingPseudoHeader)),
        Violation("two :status", .part(Server.headers([":status": "200", ":status": "200"])), malformed(.duplicatePseudoHeader)),
        Violation("a :status of 2 digits", .part(Server.headers([":status": "20"])), malformed(.invalidPseudoHeaderValue)),
        Violation("a request's pseudo-header field", .part(Server.headers([":status": "200", ":path": "/"])), malformed(.invalidPseudoHeader)),
        Violation("an unknown pseudo-header field", .part(Server.headers([":status": "200", ":a": "/"])), malformed(.invalidPseudoHeader)),
        Violation("a capital in a name", .part(Server.headers([":status": "200", "aB": "1"])), malformed(.invalidName)),
        Violation("an empty name", .part(Server.headers([":status": "200", "": "1"])), malformed(.invalidName)),
        Violation("a line end in a value", .part(Server.headers([":status": "200", "a": "1\r\nb: 2"])), malformed(.invalidValue)),
        Violation("a space before a value", .part(Server.headers([":status": "200", "a": " 1"])), malformed(.invalidValue)),
        Violation("connection", .part(Server.headers([":status": "200", "connection": "close"])), malformed(.connectionSpecificField)),
        Violation("transfer-encoding", .part(Server.headers([":status": "200", "transfer-encoding": "chunked"])), malformed(.connectionSpecificField)),
        Violation("keep-alive in trailers", .part(ok, Server.headers(["keep-alive": "1"])), malformed(.connectionSpecificField)),
        Violation("content-length that isn't a number", .part(Server.headers([":status": "200", "content-length": "1x"])), malformed),
        Violation("content-length twice", .part(Server.headers([":status": "200", "content-length": "1", "content-length": "2"])), malformed),
        Violation("more than content-length", .part(Server.headers([":status": "200", "content-length": "1"]), [0, 2]), "0 reset contentLengthMismatch 0x10e"),
        Violation("less than content-length", .response(Server.headers([":status": "200", "content-length": "3"]), Server.data("ab")),
                  "0 reset contentLengthMismatch 0x10e"),
        Violation("less than content-length, with trailers", .response(Server.headers([":status": "200", "content-length": "3"]), Server.headers(["a": "b"])),
                  "0 reset contentLengthMismatch 0x10e"),
        Violation("a body with 204", .part(Server.headers([":status": "204"]), Server.data("a")), "0 reset contentLengthMismatch 0x10e"),
        Violation("HEADERS longer than any allowed", .part([1] + varint(1 << 40)), "0 reset fieldSectionTooLarge 0x107"),
        // Allowed.
        Violation("content-length twice alike", .response(Server.headers([":status": "200", "content-length": "0", "content-length": "0, 0"])), "0 end"),
        Violation("settings nobody knows", control(Server.settings([0x21: 1, 0x21: 2, 0x4D44: 7])) + .response(ok), "0 end"),
    ]

    /// A name's length past its 5-bit prefix, for an insertion with a literal name.
    static func varintPrefixed(_ value: Int) -> [UInt8] { Array(prefixInteger(value, bits: 5, flags: 0).dropFirst()) }

    @Test(arguments: violations) func rule(_ violation: Violation) throws {
        for cut in violation.input.contains(where: { $0.bytes.count > 1_000 }) ? [Int.max, 501] : [Int.max, 1, 7] {
            var harness = ClientHarness()
            try harness.request()
            let other = try harness.request("POST", endStream: false)
            harness.flush()
            harness.receive(violation.input, cut: cut)
            harness.endData()
            #expect(harness.log.last == violation.result, "cut every \(cut)")
            if violation.result.hasPrefix("failed ") {
                // For good.
                #expect(harness.connection.failure == .connection(HTTP3ErrorCode(rawValue: UInt64(violation.result.dropFirst(9), radix: 16)!)))
                #expect(throws: HTTP3OpenStreamError.connectionClosing) { try harness.request() }
                #expect(harness.connection.sendData(byteCount: 1, endStream: false, on: other) == nil)
                harness.log.removeAll()
                harness.receive([Delivery(stream: 4, bytes: Self.ok)])
                #expect(harness.log == [violation.result])
            } else {
                // The other stream goes on.
                #expect(harness.connection.streamCount == 1)
                harness.log.removeAll()
                harness.receive([Delivery(stream: 4, bytes: Self.ok, isEnd: true)], cut: cut)
                #expect(harness.log == ["4 200", "4 head -", "4 end"])
            }
        }
    }

    /// The streams the connection can't do without, stopped by the server.
    @Test(arguments: [ClientHarness.control, ClientHarness.encoder, ClientHarness.decoder]) func stoppedCriticalStream(id: UInt64) {
        var harness = ClientHarness()
        #expect(throws: HTTP3Error.connection(.closedCriticalStream)) { try harness.connection.didStopSending(HTTP3StreamID(id)) }
        #expect(harness.connection.failure == .connection(.closedCriticalStream))
    }

    // MARK: - QPACK both ways

    /// A server that uses its table freely, its encoder stream arriving late or early, whole or in pieces: every response comes out,
    /// and the server's encoder accepts every acknowledgment.
    @Test(arguments: 0..<30) func responsesWithTheTable(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        var options = HTTP3ClientOptions()
        options.tableCapacity = [200, 600, 4_096].randomElement(using: &random)!
        options.maximumBlockedStreams = 8
        var harness = ClientHarness(options: options)
        var server = QPACKEncoder(maximumTableCapacity: options.tableCapacity)
        server.setPeerSettings(maximumTableCapacity: UInt64(options.tableCapacity), blockedStreams: 8)
        harness.receive([Server.opening(), Delivery(stream: 7, bytes: [2])])
        harness.flush()
        harness.removeSent()
        var wasBlocked = false
        for _ in 0..<30 {
            var responses: [Delivery] = [], instructions: [UInt8] = [], expected: [UInt64: [String]] = [:]
            for _ in 0..<Int.random(in: 1...8, using: &random) {
                let stream = try harness.request().rawValue
                let fields = [(":status", "200"), ("server", "a server"), ("x-one", "\(Int.random(in: 0..<6, using: &random))"), ("x-two", String(repeating: "z", count: 60))]
                    .map { Field(name: Array($0.0.utf8), value: Array($0.1.utf8)) }
                let encoded = try encodeSection(&server, store(fields), stream: stream)
                instructions += encoded.instructions
                let trailers = try encodeSection(&server, store([fields[2]]), stream: stream)
                instructions += trailers.instructions
                responses.append(Delivery(stream: stream, bytes: h3frame(1, encoded.section) + Server.data("body") + h3frame(1, trailers.section), isEnd: true))
                expected[stream] = ["200"] + fields.dropFirst().map { "\(String(decoding: $0.name, as: UTF8.self)): \(String(decoding: $0.value, as: UTF8.self))" }
                    + ["head -", "data body", "trailers", "x-one: \(String(decoding: fields[2].value, as: UTF8.self))", "end"]
            }
            responses.shuffle(using: &random)
            responses.insert(Delivery(stream: 7, bytes: instructions), at: Int.random(in: 0...responses.count, using: &random))
            harness.log = []
            for delivery in responses {
                harness.receive([delivery], cut: Int.random(in: 1...40, using: &random))
                wasBlocked = wasBlocked || harness.unreadByteCount(delivery.stream) > 0
                if Bool.random(using: &random) { harness.flush() }
            }
            harness.endData()
            for (stream, lines) in expected { #expect(harness.log.filter { $0.hasPrefix("\(stream) ") } == lines.map { "\(stream) \($0)" }) }
            harness.flush()
            let acknowledgments = harness.sent[ClientHarness.decoder] ?? []
            #expect(try server.processDecoderStream(acknowledgments.span.bytes) == acknowledgments.count)
            #expect(server.unacknowledgedSectionCount == 0 && server.acknowledgedInsertCount == server.insertCount)
            harness.removeSent()
        }
        #expect(harness.connection.streamCount == 0)
        #expect(wasBlocked || seed != 0)
    }

    /// More responses blocked than allowed end the connection; one given up while blocked is told to the server.
    @Test func blockedStreamsAreBounded() throws {
        var options = HTTP3ClientOptions()
        options.maximumBlockedStreams = 2
        var harness = ClientHarness(options: options)
        for _ in 0..<4 { try harness.request() }
        harness.flush()
        harness.removeSent()
        let blocked = h3frame(1, [2, 0, 0xD9, 0x80])
        harness.receive([Delivery(stream: 0, bytes: blocked + Server.data("abc")), Delivery(stream: 4, bytes: blocked)])
        // Its data is left to the transport.
        #expect(harness.log.isEmpty && harness.unreadByteCount(0) == 5)
        harness.connection.cancel(HTTP3StreamID(4))
        harness.flush()
        #expect(harness.sent[ClientHarness.decoder] == [0x44])
        harness.receive([Delivery(stream: 8, bytes: blocked)])
        #expect(harness.connection.failure == nil)
        harness.receive([Delivery(stream: 12, bytes: blocked)])
        #expect(harness.log == ["failed 0x200"])
    }

    /// Requests use the server's table once it has said what it took, and never wait for it: not in early data either, though an earlier connection's settings have one.
    @Test(arguments: [false, true], [false, true]) func requestsWithTheTable(isEarly: Bool, releases: Bool) throws {
        var harness = ClientHarness(), server = QPACKDecoder(maximumTableCapacity: 4_096, maximumBlockedStreams: 0), sizes: [Int] = []
        harness.releases = releases
        if isEarly {
            var settings = HTTP3Settings()
            settings.qpackMaxTableCapacity = 4_096
            harness.connection.rememberSettings(settings)
        }
        harness.receive([Delivery(stream: 11, bytes: [3])])
        for index in 0..<20 {
            if index == 5 { harness.receive([Server.opening(settings: [1: 4_096, 7: 100])]) }
            let stream = try harness.request("GET", "/", fields: [("x-token", String(repeating: "t", count: 50)), ("X-Other", "\(index)")])
            // Its instructions arrive after it.
            harness.flush()
            let request = try harness.sentRequest(stream)
            let fields = try #require(try decodeSection(&server, request.section, stream: stream.rawValue))
            #expect(fields.count == 6 && fields[4].value.count == 50 && String(decoding: fields[5].value, as: UTF8.self) == "\(index)")
            sizes.append(request.section.count)
            let instructions = harness.sent[ClientHarness.encoder] ?? []
            // Before the settings its stream's type alone, and no field that refers to the table: the section's prefix is two zeros.
            if index < 5 { #expect(instructions.count == (index == 0 ? 1 : 0) && Array(request.section.prefix(2)) == [0, 0]) }
            try applyEncoderStream(&server, index == 0 ? Array(instructions.dropFirst()) : instructions)
            harness.receive([Delivery(stream: 11, bytes: decoderInstructions(&server)), Delivery(stream: stream.rawValue, bytes: Self.ok, isEnd: true)])
            harness.removeSent()
        }
        #expect(harness.connection.failure == nil && sizes[4] == sizes[0])
        #expect(try #require(sizes.last) < sizes[0] / 2, "\(sizes)")
    }

    // MARK: - Streams given up

    /// Between any two events of a response, cancelling its stream ends it, and the next one is read as if nothing happened.
    @Test func cancellingBetweenEvents() throws {
        let input = Server.headers([":status": "200", "a": "b", "content-length": "6"]) + Server.data("abc") + Server.data("def") + Server.headers(["t": "1"])
        for stop in 0..<10 {
            var harness = ClientHarness()
            let first = try harness.request(), second = try harness.request()
            var start = 0, count = 0
            while true {
                if count == stop { harness.connection.cancel(first) }
                count += 1
                var consumed = 0
                let event = try harness.connection.next(in: input.span.bytes.extracting(start...), isFinished: true, on: first, consumed: &consumed)
                start += consumed
                if case .needsMore = event { break }
                #expect(count <= stop)
            }
            #expect(start == input.count && count > min(stop, 9))
            harness.receive([Delivery(stream: second.rawValue, bytes: Self.ok, isEnd: true)])
            #expect(harness.log == ["4 200", "4 head -", "4 end"], "stopped at \(stop)")
            harness.flush()
            #expect(harness.connection.streamCount == 0)
        }
    }

    // MARK: - Opening streams

    @Test func noStreamsAfterGoaway() throws {
        var harness = ClientHarness()
        try harness.request()
        harness.receive([Server.opening(Server.goaway(4))])
        #expect(harness.connection.isClosingOrFailed == true)
        #expect(throws: HTTP3OpenStreamError.connectionClosing) { try harness.request() }
        harness.receive(.response(Self.ok))
        #expect(harness.log.last == "0 end")

        var closed = ClientHarness()
        closed.connection.close()
        #expect(throws: HTTP3OpenStreamError.connectionClosing) { try closed.request() }
        closed.flush()
        #expect(closed.sent[ClientHarness.control]?.suffix(3) == [7, 1, 0])
    }

    @Test func requestsThatCannotBeSent() {
        func open(_ method: String = "GET", _ scheme: String = "https", _ authority: String = "a", _ path: String = "/") -> HTTP3OpenStreamError? {
            var harness = ClientHarness()
            do throws(HTTP3OpenStreamError) {
                try harness.connection.openStream(HTTP3StreamID(0), method: Array(method.utf8).span.bytes, scheme: Array(scheme.utf8).span.bytes,
                                                  authority: Array(authority.utf8).span.bytes, path: Array(path.utf8).span.bytes, fields: HTTPFieldStore(), endStream: true)
                return nil
            } catch {
                harness.flush()
                #expect(harness.sent[0] == nil && harness.connection.streamCount == 0)
                return error
            }
        }
        for error in [open(""), open("G T"), open("GET", ""), open("GET", "https", "a", ""), open("GET", "https", "a", "a"), open("GET", "https", "a", "/a b"),
                      open("GET", "https", "a", "/\r\nx"), open("GET", "https", "u@a"), open("GET", "https", "a\n"), open("GET", "https", "a", "*"),
                      open("GET", "https", ""), open("CONNECT"), open("CONNECT", "", "", ""), open("CONNECT", "", "a", "/")] {
            #expect(error == .invalidRequest)
        }
        #expect(open("OPTIONS", "https", "a", "*") == nil)
        #expect(open("CONNECT", "", "a:1", "") == nil)
        #expect(open("GET", "coap", "") == nil)
        var harness = ClientHarness()
        #expect(throws: HTTP3OpenStreamError.invalidField(at: 1)) { try harness.request(fields: [("a", "b"), ("Host", "c")]) }
        // `:method GET`, `:scheme https`, `:authority example.com`, `:path /`: 10 + 12 + 21 + 6, and 32 each.
        harness.receive([Server.opening(settings: [6: 49 + 128 + 34])])
        #expect(throws: HTTP3OpenStreamError.fieldSectionTooLarge) { try harness.request(fields: [("a", "bc")]) }
        #expect(throws: Never.self) { try harness.request(fields: [("a", "b")]) }
    }

    /// Heads of any size, of characters Huffman's code makes longer.
    @Test(arguments: [0, 40, 48, 52, 56, 60, 16_300, 70_000]) func requestHeads(byteCount: Int) throws {
        var harness = ClientHarness()
        let value = String(repeating: "\\{~^", count: byteCount / 4)
        let stream = try harness.request("GET", "/", fields: (0..<3).map { ("x-\($0)", value + "\($0)") })
        harness.flush()
        var decoder = QPACKDecoder(maximumTableCapacity: 0, maximumFieldSectionSize: 1 << 20)
        let fields = try decodeSection(&decoder, harness.sentRequest(stream).section, stream: 0)
        #expect(fields?.count == 7 && fields?.last?.value == Array((value + "2").utf8))
    }

    // MARK: - Sending bodies

    /// Transports that take any number of bytes at a time, on two requests at once.
    @Test(arguments: 0..<20) func bodies(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let body = SampleBytes.random(100_000, seed: seed)
        var harness = ClientHarness()
        let stream = try harness.request("POST", endStream: false)
        let other = try harness.request("PUT", endStream: false)
        #expect(harness.connection.sendData(byteCount: 0, endStream: true, on: other) == 0)
        #expect(harness.connection.sendData(byteCount: 0, endStream: true, on: other) == nil)
        #expect(harness.connection.sendData(byteCount: 0, endStream: false, on: stream) == 0)
        var framed = 0, sent = 0
        while sent < body.count {
            if framed < body.count {
                let count = Int.random(in: 1...min(body.count - framed, 30_000), using: &random)
                let result = harness.connection.sendData(byteCount: count, endStream: framed + count == body.count, on: stream)
                let taken = try #require(result)
                #expect(taken == (framed == sent ? count : 0))
                framed += taken
            }
            sent += harness.flush(body, from: sent) { Int.random(in: 0...1 << Int.random(in: 0..<16, using: &random), using: &random) }
            // Full streams are passed over, until they aren't.
            #expect(harness.connection.hasOutput == false)
            for id in [UInt64](arrayLiteral: 0, 2, 4, 6, 10) { harness.connection.didBecomeWritable(HTTP3StreamID(id)) }
        }
        harness.flush()
        #expect(framed == body.count && harness.finished == [0, 4])
        #expect(try harness.sentRequest(stream).body == body)
        #expect(try harness.sentRequest(other).frameCount == 1)
        #expect(harness.connection.sendData(byteCount: 1, endStream: true, on: stream) == nil)
        harness.receive(.response(Self.ok) + [Delivery(stream: 4, bytes: Self.ok, isEnd: true)])
        #expect(harness.connection.streamCount == 0)
    }

    /// A response before the request's end: the rest can still be sent, until the server says it doesn't want it.
    @Test func earlyResponses() throws {
        var harness = ClientHarness()
        for (index, stops) in [false, true].enumerated() {
            let stream = try harness.request("POST", endStream: false)
            #expect(harness.connection.sendData(byteCount: 10, endStream: false, on: stream) == 10)
            harness.receive([Delivery(stream: stream.rawValue, bytes: Self.ok, isEnd: true)])
            #expect(harness.log.last == "\(4 * index) end" && harness.connection.streamCount == 1)
            if stops {
                try harness.connection.didStopSending(stream)
                #expect(harness.connection.sendData(byteCount: 1, endStream: true, on: stream) == nil)
            } else {
                harness.flush([UInt8](repeating: 1, count: 10))
                #expect(harness.connection.sendData(byteCount: 0, endStream: true, on: stream) == 0)
            }
            harness.flush()
            #expect(harness.connection.streamCount == 0)
        }
    }

    // MARK: - Hostile servers

    /// Frames and streams that carry nothing: allowed for a while, not without end.
    @Test(arguments: [Server.data(""), grease, h3frame(0x21, [])]) func idleFrames(_ input: [UInt8]) throws {
        var options = HTTP3ClientOptions()
        options.maximumIdleFrameCount = 100
        var harness = ClientHarness(options: options)
        try harness.request()
        harness.receive(.part(Self.ok))
        for _ in 0..<100 { harness.receive(.part(input)) }
        #expect(harness.connection.failure == nil)
        // Progress makes room.
        harness.receive(.part(Server.data("x")))
        for _ in 0..<16 { harness.receive(.part(input)) }
        #expect(harness.connection.failure == nil)
        harness.receive(.part(input))
        #expect(harness.log.last == "failed 0x107")
    }

    @Test func idleStreams() {
        var options = HTTP3ClientOptions()
        options.maximumIdleFrameCount = 100
        var harness = ClientHarness(options: options)
        for index in 0..<100 { harness.receive([Delivery(stream: UInt64(4 * index + 3), bytes: [0x21])]) }
        #expect(harness.connection.failure == nil)
        harness.receive([Delivery(stream: 403, bytes: [0x21])])
        #expect(harness.log.last == "failed 0x107")
        // Types that never come: the one there is no place for is refused.
        var other = ClientHarness()
        for index in 0..<33 { other.receive([Delivery(stream: UInt64(4 * index + 3), bytes: [0x40])]) }
        #expect(other.log == ["131 stop 0x103"])
    }

    @Test func interimResponsesWithoutEnd() throws {
        var harness = ClientHarness()
        try harness.request()
        for _ in 0..<101 { harness.receive(.part(Server.headers([":status": "102"]))) }
        #expect(harness.log.suffix(2) == ["0 102", "0 reset tooManyInterimResponses 0x107"])
    }

    @Test func fieldSectionTooLarge() throws {
        var options = HTTP3ClientOptions()
        options.maximumFieldSectionSize = 200
        var harness = ClientHarness(options: options)
        try harness.request()
        try harness.request()
        harness.receive(.part(Server.headers([":status": "200", "a": "1", "b": "1", "c": "1", "d": "1", "e": "1", "f": "1"])))
        #expect(harness.log.suffix(2) == ["0 d: 1", "0 reset fieldSectionTooLarge 0x107"])
        harness.receive([Delivery(stream: 4, bytes: Self.ok, isEnd: true)])
        #expect(harness.log.last == "4 end")
    }

    /// Acknowledgments nobody reads: insertions' add up to one, so what waits stays small.
    @Test func repliesNobodyReads() throws {
        var harness = ClientHarness()
        harness.receive([Delivery(stream: 7, bytes: [2, 0x3F, 0x45])])
        for _ in 0..<5_000 { harness.receive([Delivery(stream: 7, bytes: [0x41, 0x61, 0x01, 0x62])]) }
        #expect(harness.connection.failure == nil)
        harness.flush()
        #expect(try #require(harness.sent[ClientHarness.decoder]).count < 10)
    }

    /// Nor do cancellations get lost when the transport takes nothing for a while.
    @Test func cancellationsNobodyReads() throws {
        var harness = ClientHarness()
        for _ in 0..<3_000 { try harness.connection.cancel(harness.request()) }
        harness.flush()
        let sent = try #require(harness.sent[ClientHarness.decoder])
        #expect(decoderStreamInstructions(Array(sent.dropFirst())).cancelled == (0..<3_000).map { 4 * $0 })
        #expect(harness.sent[0] == nil && harness.connection.streamCount == 0)
    }

    /// Recorded exchanges with bytes changed, dropped, and repeated, in any order: any outcome but a trap, and never a broken frame
    /// sent.
    @Test func mutatedExchanges() throws { try Self.mutate(rounds: 4_000, seed: 3) }

    static func mutate(rounds: Int, seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let inputs = exchanges.map(\.input) + violations.map(\.input).filter { $0.allSatisfy { $0.bytes.count < 1_000 } }
        for _ in 0..<rounds {
            var input: [Delivery] = []
            for _ in 0..<Int.random(in: 1...4, using: &random) { input += inputs.randomElement(using: &random)! }
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                let place = Int.random(in: 0..<input.count, using: &random)
                switch Int.random(in: 0..<8, using: &random) {
                case 0: input[place].stream = UInt64.random(in: 0..<16, using: &random)
                case 1: input[place].isEnd.toggle()
                case 2: input.swapAt(place, 0)
                default:
                    guard !input[place].bytes.isEmpty else { continue }
                    let index = Int.random(in: 0..<input[place].bytes.count, using: &random)
                    switch Int.random(in: 0..<4, using: &random) {
                    case 0: input[place].bytes[index] = UInt8.random(in: 0...255, using: &random)
                    case 1: input[place].bytes[index] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                    case 2: input[place].bytes.remove(at: index)
                    default: input[place].bytes.insert(input[place].bytes.randomElement(using: &random)!, at: index)
                    }
                }
            }
            var options = HTTP3ClientOptions()
            if Bool.random(using: &random) {
                options.tableCapacity = Int.random(in: 0...300, using: &random)
                options.maximumFieldSectionSize = Int.random(in: 0...300, using: &random)
                options.maximumBlockedStreams = Int.random(in: 0...2, using: &random)
            }
            var harness = ClientHarness(options: options)
            for _ in 0..<Int.random(in: 1...3, using: &random) { try harness.request() }
            let upload = try harness.request("POST", endStream: false)
            harness.flush()
            harness.receive(input, cut: Bool.random(using: &random) ? Int.max : Int.random(in: 1...30, using: &random), endsAlone: Bool.random(using: &random))
            let count = harness.connection.sendData(byteCount: 1_000, endStream: true, on: upload)
            #expect(count == nil || harness.connection.failure == nil)
            harness.flush([UInt8](repeating: 0x61, count: 1_000))
            _ = try harness.sentRequest(upload)
        }
    }
}

@Suite(.bulk) struct ClientConnectionBulkTests {
    @Test(arguments: 0..<16) func mutatedExchanges(seed: Int) throws { try ClientConnectionTests.mutate(rounds: 25_000, seed: UInt64(100 + seed)) }
}
