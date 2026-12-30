import Bytes
import SwingCore
import Testing

/// What's different for IPv6 in a run with invented times and packets. (The rest of it is ``SessionTests``'.)
struct IPv6SessionTests {
    private typealias Run = SessionTests.Run

    private static func endpoint(_ text: String, zone: String = "") -> Endpoint { Endpoint(IPAddress(ipv6: Array(text.utf8).span.bytes)!, zone: Array(zone.utf8)) }

    private static let host = endpoint("2001:db8::1"), router = endpoint("fe80::1", zone: "en0")

    private static func run(_ change: (inout PingSettings) -> Void = { _ in }, to destination: Endpoint = host, hidesDuplicates: Bool = false) -> Run {
        Run(change, to: destination, hidesDuplicates: hidesDuplicates)
    }

    /// Hands over an answer to a request, or any other message.
    private static func receive(
        _ message: [UInt8], isReply: Bool = true, from sender: Endpoint = host, hopLimit: Int32? = 64, headerTrafficClass: Int32? = nil, trafficClass: Int32? = nil, _ run: inout Run
    ) {
        var message = message
        if isReply { message[0] = 129 }
        let envelope = Envelope(from: sender, arrival: run.time, trafficClass: trafficClass, hopLimit: hopLimit, headerTrafficClass: headerTrafficClass)
        let isWhole = run.session.receive(message.span.bytes, envelope, now: run.time, run.wallTime) { "<\($0.address)>".utf8.map(\.self) }
        #expect(isWhole)
    }

    /// The system makes the checksum, and refuses nothing else.
    @Test func `a packet`() {
        for size in [0, 1, 7, 8, 56, 1400, 65527] {
            var run = Self.run { $0.byteCount = size }
            for number in 0..<3 {
                let message = run.send()
                #expect(message.count == 8 + size && message[0..<8] == [128, 0, 0, 0, 0x12, 0x34, 0, UInt8(number)], "\(size) bytes")
                if size >= 8 { #expect(message[8..<16] == [0x65, 0x53, 0xF1, 0, 0, 3, 0xD0, 0x90]) }
                #expect(message.dropFirst(16).elementsEqual((8..<max(size, 8)).map { UInt8(truncatingIfNeeded: $0) }))
            }
        }
    }

    @Test func greetings() {
        var run = Self.run()
        run.session.appendGreeting(from: Self.endpoint("2001:db8::2"))
        #expect(run.text() == "PING6(104=40+8+56 bytes) 2001:db8::2 --> 2001:db8::1\n")
        run = Self.run({ $0.sweep = PingSettings.Sweep(smallest: 6, largest: 10, step: 2) }, to: Self.endpoint("ff02::1", zone: "en0"))
        run.session.appendGreeting(from: Self.router)
        #expect(run.text() == "PING6(40+8+[6...10] bytes) fe80::1%en0 --> ff02::1%en0\n")
    }

    @Test func `an answer`() {
        var run = Self.run()
        let request = run.send()
        run.pass(12)
        Self.receive(request, &run)
        #expect(run.text() == "64 bytes from 2001:db8::1, icmp_seq=0 hlim=64 time=12.000 ms\n")
        Self.receive(request, from: Self.router, hopLimit: 255, headerTrafficClass: 184, trafficClass: 3, &run)
        #expect(run.text() == "64 bytes from fe80::1%en0, icmp_seq=0 hlim=255 time=12.000 ms tclass=184 sotc=3 (DUP!)\n")
        // (Without a hop limit it's an answer all the same.)
        Self.receive(run.send(), hopLimit: nil, &run)
        #expect(run.text() == "64 bytes from 2001:db8::1, icmp_seq=1 time=0.000 ms\n")
        #expect(run.session.exitCode == 0 && run.statistics()[0...1] == ["--- host ping statistics ---", "2 packets transmitted, 2 packets received, +1 duplicates, 0.0% packet loss"])
        // From a group many may answer.
        run = Self.run(to: Self.endpoint("ff02::1", zone: "en0"), hidesDuplicates: true)
        let shared = run.send()
        for _ in 0..<2 { Self.receive(shared, from: Self.router, &run) }
        #expect(run.text() == String(repeating: "64 bytes from fe80::1%en0, icmp_seq=0 hlim=64 time=0.000 ms\n", count: 2))
    }

    /// ping wants 16 bytes for a time, ping6 no more than the time's own 8.
    @Test func `small answers`() {
        for (size, time) in [(0, ""), (7, ""), (8, " time=3.000 ms"), (15, " time=3.000 ms")] {
            var run = Self.run { $0.byteCount = size }
            let request = run.send()
            run.pass(3)
            Self.receive(request, &run)
            #expect(run.text() == "\(8 + size) bytes from 2001:db8::1, icmp_seq=0 hlim=64\(time)\n")
        }
    }

    @Test func `what isn't an answer to this run`() {
        var run = Self.run()
        let request = run.send()
        var foreign = request
        foreign[5] ^= 1
        Self.receive(foreign, &run)
        // The request on its way; IPv4's answer; a type that nobody has.
        for type in [128, 0, 200] as [UInt8] { Self.receive([type] + request.dropFirst(), isReply: false, &run) }
        #expect(run.text().isEmpty && run.session.exitCode == 2)
        for count in 0..<8 {
            let bytes = [UInt8](repeating: 129, count: count)
            let isWhole = run.session.receive(bytes.span.bytes, Envelope(from: Self.host, arrival: 1), now: 1, run.wallTime) { _ in [] }
            #expect(!isWhole)
        }
    }

    @Test func `an answer that was changed on its way`() {
        var run = Self.run { $0.byteCount = 20 }
        var request = run.send()
        request[8 + 9] = 0xFE
        Self.receive(request, &run)
        #expect(run.text().hasPrefix("28 bytes from 2001:db8::1, icmp_seq=0 hlim=64 time=0.000 ms\nwrong data byte #9 should be 0x9 but was 0xfe\ncp:\n\t65 53 "))
        Self.receive(run.send().dropLast(3), &run)
        #expect(run.text().hasSuffix("time=0.000 ms\nwrong total length 65 instead of 68\n"))
        Self.receive(run.send() + [0], &run)
        #expect(run.text().hasSuffix("time=0.000 ms\nwrong total length 69 instead of 68\n"))
    }

    @Test func `no answers, and what's shown of requests`() {
        var run = Self.run {
            $0.count = 2
            $0.showsRequests = true
            $0.showsIdentifier = true
        }
        let request = run.send()
        #expect(run.text() == "64 bytes to 2001:db8::1, icmp_seq=0 icmp_id=4660\n")
        run.pass(1000)
        #expect(run.turn() == .send)
        #expect(run.text() == "64 bytes to 2001:db8::1, icmp_seq=1 icmp_id=4660\nRequest timeout for icmp_seq 0\n")
        Self.receive(request, &run)
        #expect(run.text() == "64 bytes from 2001:db8::1, icmp_seq=0 icmp_id=4660 hlim=64 time=1000.000 ms\n")
        #expect(run.turn() == .wait && run.turn() == .end)
    }

    // MARK: Other messages

    /// An error about a request: ours as a router saw it.
    ///
    /// - Parameter extensions: What's between the IPv6 header and the request, the first of its kind `next`.
    private static func error(_ type: UInt8, _ code: UInt8, _ rest: [UInt8] = [0, 0, 5, 0], next: UInt8 = 58, extensions: [UInt8] = [], to destination: Endpoint = host, about request: [UInt8]) -> [UInt8] {
        [type, code, 0, 0] + rest + [0x6B, 0x81, 0x23, 0x45, 0, 64, next, 1] + endpoint("2001:db8::2").address.bytes + destination.address.bytes + extensions + request
    }

    private static let dump = "Vr TC  Flow Plen Nxt Hlim\n 6 b8 12345 0040  3a   01\n2001:db8::2->2001:db8::1\nICMP6: type = 128, code = 0\n"

    @Test(arguments: [
        (1, 0, "No Route to Destination"), (1, 1, "Destination Administratively Unreachable"), (1, 2, "Destination Unreachable Beyond Scope"), (1, 3, "Destination Host Unreachable"),
        (1, 4, "Destination Port Unreachable"), (1, 5, "Destination Unreachable, Bad Code: 5"), (2, 0, "Packet too big mtu = 1280"), (3, 0, "Time to live exceeded"),
        (3, 1, "Frag reassembly time exceeded"), (3, 2, "Time exceeded, Bad Code: 2"), (4, 0, "Parameter problem: Erroneous Header pointer = 0x500"),
        (4, 1, "Parameter problem: Unknown Nextheader pointer = 0x500"), (4, 2, "Parameter problem: Unrecognized Option pointer = 0x500"), (4, 3, "Parameter problem: Bad code(3) pointer = 0x500"),
    ] as [(UInt8, UInt8, String)]) func errors(_ type: UInt8, _ code: UInt8, _ text: String) {
        var run = Self.run()
        let request = run.send()
        Self.receive(Self.error(type, code, about: request), isReply: false, from: Self.router, &run)
        #expect(run.text() == "112 bytes from <fe80::1>: \(text)\n\(Self.dump)\n")
        // About another run's, another host's, an answer, or something else than ICMPv6.
        var other = request
        other[4] ^= 1
        Self.receive(Self.error(type, code, about: other), isReply: false, &run)
        Self.receive(Self.error(type, code, to: Self.router, about: request), isReply: false, &run)
        Self.receive(Self.error(type, code, about: [129] + request.dropFirst()), isReply: false, &run)
        Self.receive(Self.error(type, code, next: 17, about: request), isReply: false, &run)
        #expect(run.text().isEmpty)
        var quiet = Self.run { $0.hidesErrors = true }
        Self.receive(Self.error(type, code, about: quiet.send()), isReply: false, &quiet)
        #expect(quiet.text().isEmpty)
    }

    /// The request is found behind extension headers, but not in a later part of a packet.
    @Test func `errors about packets with more headers`() {
        var run = Self.run()
        let request = run.send(), options: [UInt8] = [44, 1] + [UInt8](repeating: 0, count: 14)
        Self.receive(Self.error(1, 0, next: 0, extensions: options + [58, 0, 0, 1, 1, 2, 3, 4], about: request), isReply: false, &run)
        #expect(run.text().hasSuffix("\n2001:db8::2->2001:db8::1\nHBH FRAG ICMP6: type = 128, code = 0\n\n"))
        Self.receive(Self.error(1, 0, next: 0, extensions: options + [58, 0, 0, 9, 1, 2, 3, 4], about: request), isReply: false, &run)
        // One that says it's longer than there is, and one that's cut in its header.
        Self.receive(Self.error(1, 0, next: 43, extensions: [58, 255, 0, 0, 0, 0, 0, 0], about: request), isReply: false, &run)
        Self.receive(Self.error(1, 0, next: 43, extensions: [58, 0, 0, 0], about: []), isReply: false, &run)
        #expect(run.text().isEmpty)
    }

    /// An address that counts on one link may have the interface's number in it, as BSD's systems keep it.
    @Test func `errors about a link's own addresses`() {
        var run = Self.run(to: Self.router)
        let request = run.send()
        Self.receive(Self.error(1, 3, to: Self.endpoint("fe80:e::1"), about: request), isReply: false, &run)
        #expect(run.text().contains("Destination Host Unreachable\n"))
        Self.receive(Self.error(1, 3, to: Self.endpoint("fe80:e::2"), about: request), isReply: false, &run)
        #expect(run.text().isEmpty)
    }

    /// Root's `-v`: whatever comes, however little of it.
    @Test func `everything there is`() {
        var run = Self.run { $0.showsEverything = true }
        let request = run.send()
        for (next, text) in [(17, "UDP: from port 32768, to port 0 (decimal)"), (6, "TCP: from port 32768, to port 0 (decimal)"), (50, "ESP"), (59, "Unknown Header(59)")] as [(UInt8, String)] {
            Self.receive(Self.error(1, 4, next: next, about: request), isReply: false, &run)
            #expect(run.text().hasSuffix("->2001:db8::1\n\(text)\n\n"))
        }
        // At every length: "IP6..." without a whole header, "..." without what it's about.
        let whole = Self.error(3, 0, next: 60, extensions: [58, 0, 0, 0, 0, 0, 0, 0], about: request)
        for count in 8...whole.count {
            Self.receive(Array(whole.prefix(count)), isReply: false, &run)
            let text = run.text(), isKnown = count >= 8 + 40 + 8 + 8
            #expect(text.hasPrefix("\(count) bytes from <2001:db8::1>: Time to live exceeded\n"))
            #expect(count < 48 ? text.hasSuffix("exceeded\nIP6...\n\n") : text.hasSuffix(isKnown ? "DSTOPT ICMP6: type = 128, code = 0\n\n" : "...\n\n"), "\(count)")
        }
        for (type, name) in [(128, "Echo Request"), (130, "Listener Query"), (134, "Router Advertisement"), (135, "Neighbor Solicitation"), (137, "Redirect\n"), (77, "Bad ICMP type: 77")] as [(UInt8, String)] {
            Self.receive([type, 0, 0, 0, 0, 0, 0, 0], isReply: false, &run)
            #expect(run.text() == "8 bytes from <2001:db8::1>: \(name)\n")
        }
        Self.receive([137, 0, 0, 0, 0, 0, 0, 0] + Self.router.address.bytes + Self.host.address.bytes, isReply: false, &run)
        #expect(run.text() == "40 bytes from <2001:db8::1>: Redirect\nDestination: 2001:db8::1 New Target: fe80::1\n")
    }

    /// Whatever comes in, nothing is read that isn't there.
    @Test func `messages of noise`() {
        var run = Self.run { $0.showsEverything = true }, normal = Self.run()
        let request = run.send()
        normal.send()
        var state: UInt64 = 1
        func random() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 56)
        }
        let kinds: [UInt8] = [0, 43, 44, 51, 60, 58]
        for _ in 0..<20000 {
            var bytes = (0..<(Int(random()) % 120)).map { _ in random() }
            if bytes.count >= 8 {
                // Answers, errors with a likely packet in them, and anything.
                switch random() % 3 {
                case 0: bytes.replaceSubrange(0..<8, with: [129] + request[1..<8])
                case 1:
                    bytes[0] = 1 + random() % 4
                    if bytes.count >= 48 {
                        (bytes[8], bytes[14]) = (0x60, kinds[Int(random()) % 6])
                        bytes.replaceSubrange(32..<48, with: Self.host.address.bytes)
                    }
                    for index in stride(from: 48, to: bytes.count - 1, by: 8) { (bytes[index], bytes[index + 1]) = (kinds[Int(random()) % 6], random() % 3) }
                default: break
                }
            }
            for isNormal in [false, true] {
                let envelope = Envelope(from: Self.router, arrival: 1, hopLimit: 1)
                _ = isNormal ? normal.session.receive(bytes.span.bytes, envelope, now: 2, run.wallTime) { _ in [] } : run.session.receive(bytes.span.bytes, envelope, now: 2, run.wallTime) { _ in [] }
            }
            run.session.output = []
            normal.session.output = []
        }
    }
}
