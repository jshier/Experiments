import Bytes
import SwingCore
import Testing

/// A run with invented times and packets.
struct SessionTests {
    static let host: UInt32 = 0x0A00_0001, identifier: UInt16 = 0x1234
    static let millisecond: UInt64 = 1_000_000

    private static func checksum(_ message: [UInt8]) -> UInt16 { InternetChecksum.checksum(message.span.bytes) }

    /// A session, a clock, and the other end.
    struct Run {
        var session: PingSession
        var time: UInt64 = 5_000_000_000
        var wallTime = WallTime(seconds: 1_700_000_000, microseconds: 250_000)

        init(_ change: (inout PingSettings) -> Void = { _ in }, to destination: Endpoint = Endpoint(IPAddress(ipv4: SessionTests.host)), hidesDuplicates: Bool = false, zoneOffset: Int = 0) {
            var settings = PingSettings()
            change(&settings)
            session = PingSession(settings, host: Array("host".utf8), destination: destination, identifier: SessionTests.identifier, hidesDuplicates: hidesDuplicates, zoneOffset: zoneOffset)
        }

        mutating func pass(_ milliseconds: UInt64) {
            time += milliseconds * SessionTests.millisecond
            let microseconds = wallTime.microseconds + Int(milliseconds) * 1000
            wallTime = WallTime(seconds: wallTime.seconds + microseconds / 1_000_000, microseconds: microseconds % 1_000_000)
        }

        /// Sends the next packet, and gives it back.
        @discardableResult
        mutating func send(failing: Bool = false) -> [UInt8] {
            session.prepare(at: wallTime)
            let message = Array(copying: session.packet.message)
            session.didSend(at: time, wallTime, byteCount: message.count, failed: failing)
            session.restart(at: time)
            return message
        }

        /// The timer's turn, as the program takes it.
        mutating func turn() -> PingSession.Turn {
            let turn = session.turn()
            if case .send = turn { send() }
            session.endTurn(at: time, wallTime)
            return turn
        }

        /// Hands over the answer to a request, or anything else.
        mutating func receive(_ message: [UInt8], isReply: Bool = true, options: [UInt8] = [], ttl: UInt8 = 64, from sender: UInt32 = SessionTests.host, trafficClass: Int32? = nil, clockDelay: UInt64 = 0) {
            var message = message
            if isReply { message[0] = message[0] == 8 ? 0 : message[0] + 1 }
            var packet = [UInt8](repeating: 0, count: 20) + options + message
            packet[0] = 0x40 | UInt8(5 + options.count / 4)
            packet[8] = ttl
            let (time, wallTime) = (time, wallTime)
            let isWhole = session.receive(packet.span.bytes, Envelope(from: Endpoint(IPAddress(ipv4: sender)), arrival: time - clockDelay, trafficClass: trafficClass), now: time, wallTime) { "<\($0.address.value >> 24)>".utf8.map(\.self) }
            #expect(isWhole)
        }

        mutating func text() -> String {
            defer { session.output = [] }
            return String(decoding: session.output, as: UTF8.self)
        }

        mutating func statistics() -> [String] {
            _ = text()
            session.appendStatistics()
            return text().split(separator: "\n").map(String.init)
        }
    }

    @Test func `a packet, whose checksum fits`() {
        for size in [0, 1, 7, 8, 9, 16, 55, 56, 57, 1400, 65507] {
            var run = Run { $0.byteCount = size }
            for number in 0..<3 {
                let message = run.send()
                #expect(message.count == 8 + size && Self.checksum(message) == 0, "\(size) bytes")
                #expect(message[0...1] == [8, 0] && message[4...7] == [0x34, 0x12, 0, UInt8(number)])
                if size >= 8 { #expect(message[8..<16] == [0x65, 0x53, 0xF1, 0, 0, 3, 0xD0, 0x90]) }
                #expect(message.dropFirst(16).elementsEqual((8..<max(size, 8)).map { UInt8(truncatingIfNeeded: $0) }))
            }
        }
        // The time of day in ICMP's own field, and a pattern.
        var run = Run {
            $0.request = .timestamp
            $0.pattern = [1, 2, 3]
        }
        let message = run.send()
        #expect(message.count == 8 + 12 + 56 && Self.checksum(message) == 0)
        #expect(message[8..<12].reduce(0) { $0 << 8 | UInt32($1) } == UInt32(1_700_000_000 % 86400 * 1000 + 250))
        #expect(message[28..<33] == [1, 2, 3, 1, 2])
    }

    @Test func `an answer`() {
        var run = Run()
        let request = run.send()
        run.pass(12)
        run.receive(request)
        #expect(run.text() == "64 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=12.000 ms\n")
        run.receive(request, trafficClass: 3)
        #expect(run.text() == "64 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=12.000 ms tc=3 (DUP!)\n")
        #expect(run.session.exitCode == 0)
        #expect(run.statistics() == ["--- host ping statistics ---", "1 packets transmitted, 1 packets received, +1 duplicates, 0.0% packet loss", "round-trip min/avg/max/stddev = 12.000/12.000/12.000/0.000 ms"])
        // It isn't the time of day that counts: somebody set the clock.
        let second = run.send()
        run.wallTime = WallTime(seconds: 5, microseconds: 0)
        run.pass(1)
        run.receive(second)
        #expect(run.text() == "64 bytes from 10.0.0.1: icmp_seq=1 ttl=64 time=1.000 ms\n")
    }

    @Test func `what isn't an answer to this run`() {
        var run = Run(), other = Run()
        let request = run.send()
        var foreign = other.send()
        foreign[4] ^= 1
        run.receive(foreign)
        // An echo request on its way, which a socket on loopback sees as well.
        run.receive(request, isReply: false)
        #expect(run.text().isEmpty && run.session.exitCode == 2)
        // Too short to be anything.
        for count in 0..<28 {
            let bytes = [UInt8](repeating: 0x45, count: count)
            let isWhole = run.session.receive(bytes.span.bytes, Envelope(from: Endpoint(IPAddress(ipv4: 1)), arrival: 1), now: 1, run.wallTime) { _ in [] }
            #expect(!isWhole)
        }
        #expect(run.statistics()[1] == "1 packets transmitted, 0 packets received, 100.0% packet loss")
    }

    /// An answer that says it left long ago is shown as ping shows it, but doesn't decide how long to wait.
    @Test func `an answer to nothing that was sent`() {
        var run = Run { $0.count = 1 }
        let request = run.send()
        run.pass(2)
        var forged = request
        (forged[6], forged[7]) = (0x13, 0x88)
        forged[11] = 0
        run.receive(forged)
        #expect(run.text().hasPrefix("64 bytes from 10.0.0.1: icmp_seq=5000 ttl=64 time=2"))
        #expect(run.turn() == .wait)
        #expect(run.session.due == run.time + 1000 * Self.millisecond)
        // The same number, but not the bytes that were sent with it; and one from before it left.
        var changed = request
        changed[15] ^= 0x40
        run.receive(changed)
        #expect(run.text().contains("icmp_seq=0 ttl=64 time=1.936"))
        run.receive(request, clockDelay: 10 * Self.millisecond)
        #expect(run.text().contains("time=-8.000 ms (DUP!)"))
    }

    @Test func `no answers`() {
        var run = Run { $0.count = 3 }
        run.send()
        for number in 0..<2 {
            run.pass(1000)
            #expect(run.turn() == .send)
            #expect(run.text() == "Request timeout for icmp_seq \(number)\n")
        }
        // All of them are sent: ten seconds for one to come, then the end.
        run.pass(1000)
        #expect(run.turn() == .wait)
        #expect(run.session.due == run.time + 10000 * Self.millisecond && run.text().isEmpty)
        #expect(run.turn() == .end)
        #expect(run.session.exitCode == 2)
    }

    /// Only one more missing than ever before is told of.
    @Test func `a late answer`() {
        var run = Run()
        let first = run.send()
        run.pass(1000)
        _ = run.turn()
        #expect(run.text() == "Request timeout for icmp_seq 0\n")
        run.receive(first)
        #expect(run.text() == "64 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=1000.000 ms\n")
        run.pass(1000)
        _ = run.turn()
        #expect(run.text().isEmpty)
        run.pass(1000)
        _ = run.turn()
        #expect(run.text() == "Request timeout for icmp_seq 2\n")
    }

    @Test(arguments: [(400, 1), (999, 1), (1400, 2), (2600, 5)] as [(UInt64, UInt64)]) func `twice the longest in whole seconds`(_ milliseconds: UInt64, _ seconds: UInt64) {
        var run = Run { $0.count = 2 }
        let request = run.send()
        run.pass(milliseconds)
        run.receive(request)
        run.send()
        #expect(run.turn() == .wait)
        #expect(run.session.due == run.time + seconds * 1000 * Self.millisecond)
        #expect(!run.session.isSatisfied)
    }

    @Test func `answers later than asked for`() {
        var run = Run {
            $0.hidesLate = true
            $0.waitMilliseconds = 5
        }
        let first = run.send(), second = run.send()
        run.pass(5)
        run.receive(first)
        #expect(!run.text().isEmpty)
        run.pass(1)
        run.receive(second)
        #expect(run.text().isEmpty)
        #expect(run.statistics()[1] == "2 packets transmitted, 2 packets received, 0.0% packet loss, 1 packets out of wait time")
    }

    /// The numbers wrap at 65,536, and duplicates are known among the last 1,024.
    @Test func `many packets`() {
        var run = Run { $0.isQuiet = true }
        for number in 0..<70000 {
            let request = run.send()
            run.receive(request)
            if number % 1000 == 0 { run.receive(request) }
        }
        #expect(run.statistics()[1] == "70000 packets transmitted, 70000 packets received, +70 duplicates, 0.0% packet loss")
    }

    @Test func `sizes one after the other`() {
        var run = Run {
            $0.sweep = PingSettings.Sweep(smallest: 6, largest: 11, step: 2)
            $0.count = 2
        }
        run.session.appendGreeting(source: nil)
        #expect(run.text() == "PING host (10.0.0.1): (6 ... 11) data bytes\n")
        var requests = [run.send()]
        while case .send = run.session.turn() {
            requests.append(run.send())
            #expect(Self.checksum(requests.last!) == 0)
        }
        #expect(requests.map(\.count) == [14, 14, 16, 16, 18, 18])
        // An answer is as long as its own request was, not as the last one.
        for request in requests { run.receive(request) }
        #expect(run.text() == (0..<6).map { "\(14 + $0 / 2 * 2) bytes from 10.0.0.1: icmp_seq=\($0) ttl=64\n" }.joined())
    }

    /// Longer than anything a sweep sends, with a number that it never gets to.
    @Test func `a forged answer to a sweep`() {
        var run = Run {
            $0.sweep = PingSettings.Sweep(smallest: 0, largest: 40, step: 10)
            $0.count = 1
        }
        var forged = run.send() + [UInt8](repeating: 0xAA, count: 2000)
        (forged[6], forged[7]) = (0xFF, 0xFF)
        run.receive(forged)
        #expect(run.text().hasPrefix("2008 bytes from 10.0.0.1: icmp_seq=65535 ttl=64"))
        // The same without the time's bytes to differ in.
        for (index, byte) in (0..<40).enumerated() { forged[8 + index] = UInt8(byte) }
        run.receive(forged)
        #expect(!run.text().isEmpty)
    }

    @Test func `an answer that was changed on its way`() {
        var run = Run { $0.byteCount = 20 }
        var request = run.send()
        request[8 + 9] = 0xFE
        run.receive(request)
        #expect(run.text() == """
        28 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=0.000 ms
        wrong data byte #9 should be 0x9 but was 0xfe
        cp:
        \t65 53 f1  0  0  3 d0 90  8 fe  a  b  c  d  e  f \n\t10 11 12 13 
        dp:
        \t65 53 f1  0  0  3 d0 90  8  9  a  b  c  d  e  f \n\t10 11 12 13 

        """)
        // One that's cut, and one with more.
        run.receive(Array(run.send().dropLast(3)))
        #expect(run.text().hasSuffix("time=0.000 ms\nwrong total length 45 instead of 48\n"))
        run.receive(run.send() + [0])
        #expect(run.text().hasSuffix("time=0.000 ms\nwrong total length 49 instead of 48\n"))
    }

    @Test func `a flood`() {
        var run = Run { $0.isFlood = true }
        let request = run.send()
        run.receive(request)
        run.send()
        #expect(run.text() == ".\u{8}.")
        #expect(run.session.due == run.time + 10 * Self.millisecond)
    }

    @Test func `bells, times, and identifiers`() {
        var run = Run({
            $0.ringsForReplies = true
            $0.ringsForLosses = true
            $0.showsTime = true
            $0.showsIdentifier = true
            $0.showsRequests = true
        }, zoneOffset: -6 * 3600)
        let request = run.send()
        #expect(run.text() == "16:13:20.250000 64 bytes to 10.0.0.1: icmp_seq=0 icmp_id=4660\n")
        run.receive(request)
        #expect(run.text() == "16:13:20.250000 64 bytes from 10.0.0.1: icmp_seq=0 icmp_id=4660 ttl=64 time=0.000 ms\u{7}\n")
        _ = run.send(failing: true)
        #expect(run.text().isEmpty)
        run.send()
        _ = run.text()
        run.session.endTurn(at: run.time, run.wallTime)
        #expect(run.text() == "\u{7}16:13:20.250000 Request timeout for icmp_seq 1\n")
    }

    @Test func `where it stands`() {
        var run = Run()
        #expect(String(decoding: run.session.status, as: UTF8.self) == "\r0/0 packets received (0.0%)\n")
        let request = run.send()
        run.pass(3)
        run.receive(request)
        run.send()
        #expect(String(decoding: run.session.status, as: UTF8.self) == "\r1/2 packets received (50.0%) 3.000 min / 3.000 avg / 3.000 max\n")
    }

    // MARK: Other messages

    /// An error about a request: a router's header, ours as it saw it, and the beginning of the request.
    private static func error(_ type: UInt8, _ code: UInt8, _ rest: [UInt8] = [0, 0, 0, 0], about request: [UInt8], transport: UInt8 = 1) -> [UInt8] {
        [type, code, 0, 0] + rest + [0x45, 0x10, 0, 84, 0xAB, 0xCD, 0x40, 0, 1, transport, 0x57, 0xA3, 192, 168, 4, 108, 10, 0, 0, 1] + request.prefix(8)
    }

    private static let dump = "Vr HL TOS  Len   ID Flg  off TTL Pro  cks      Src      Dst\n 4  5  10 0054 abcd   0 0000  01  01 57a3 192.168.4.108  10.0.0.1 \n"

    @Test(arguments: [
        (11, 0, "Time to live exceeded\n"), (11, 1, "Frag reassembly time exceeded\n"), (11, 9, "Time exceeded, Bad Code: 9\n"), (3, 0, "Destination Net Unreachable\n"),
        (3, 1, "Destination Host Unreachable\n"), (3, 3, "Destination Port Unreachable\n"), (3, 4, "frag needed and DF set (MTU 1492)\n"), (3, 13, "Communication prohibited by filter\n"),
        (3, 7, "Dest Unreachable, Bad Code: 7\n"), (4, 0, "Source Quench\n"), (5, 1, "Redirect Host(New addr: 1.2.5.212)\n"), (5, 7, "Redirect, Bad Code: 7(New addr: 1.2.5.212)\n"),
        (12, 0, "Parameter problem: pointer = 0x01\n"),
    ] as [(UInt8, UInt8, String)]) func errors(_ type: UInt8, _ code: UInt8, _ text: String) {
        var run = Run()
        let request = run.send()
        run.receive(Self.error(type, code, [1, 2, 5, 212], about: request), isReply: false, from: 0xC0A8_0401)
        #expect(run.text() == "36 bytes from <192>: \(text)\(Self.dump)\n")
        // Not about ours: another run's, or another host's.
        var other = request
        other[4] ^= 1
        run.receive(Self.error(type, code, about: other), isReply: false)
        run.receive(Self.error(type, code, about: request, transport: 17), isReply: false)
        run.receive(Array(Self.error(type, code, about: request).dropLast()), isReply: false)
        #expect(run.text().isEmpty)
        var quiet = Run { $0.hidesErrors = true }
        quiet.send()
        quiet.receive(Self.error(type, code, about: request), isReply: false)
        #expect(quiet.text().isEmpty)
    }

    /// Root's `-v`: whatever comes, however little of it.
    @Test func `everything there is`() {
        var run = Run { $0.showsEverything = true }
        let request = run.send(), whole = Self.error(3, 3, about: request, transport: 17)
        run.receive(whole, isReply: false)
        #expect(run.text() == "36 bytes from <10>: Destination Port Unreachable\n\(Self.dump.replacing("01  01 57a3", with: "01  11 57a3"))UDP: from port 2048, to port \(Int(request[2]) << 8 | Int(request[3])) (decimal)\n\n")
        for count in 8..<whole.count { run.receive(Array(whole.prefix(count)), isReply: false) }
        #expect(run.text().split(separator: "\n").count(where: { $0.hasSuffix("Unreachable") }) == 28)
        for (type, name) in [(9, "Router Advertisement"), (13, "Timestamp"), (17, "Address Mask Request"), (77, "Bad ICMP type: 77")] as [(UInt8, String)] {
            run.receive([type, 0, 0, 0, 0, 0, 0, 0], isReply: false)
            #expect(run.text() == "8 bytes from <10>: \(name)\n\n")
        }
    }

    @Test func `masks and times`() {
        var run = Run { $0.request = .mask }
        var request = run.send()
        #expect(request[0] == 17 && request.count == 68)
        request.replaceSubrange(8..<12, with: [255, 255, 255, 0])
        run.receive(request)
        #expect(run.text() == "68 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=0.000 ms mask=<255>\n")
        run = Run { $0.request = .timestamp }
        request = run.send()
        request.replaceSubrange(12..<20, with: [0, 0, 0x03, 0xE8, 0xFF, 0xFF, 0xFF, 0xFF])
        run.receive(request)
        #expect(run.text() == "76 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=0.000 ms tso=22:13:20 tsr=00:00:01 tst=1193:02:4\n")
    }

    @Test(arguments: [
        ([1, 1, 1, 0], "\nNOP\nNOP\nNOP"), ([0, 1, 1, 1], ""), ([0x44, 1, 1, 1], "\nunknown option 44\nNOP\nNOP\nNOP"),
        ([7, 7, 8, 9, 9, 9, 9, 0], "\nRR: \t<9>"), ([7, 11, 12, 9, 9, 9, 9, 0, 0, 0, 0, 0], "\nRR: \t<9>\n\t0.0.0.0"), ([7, 3, 4, 0], "\t(same route)"),
        ([131, 7, 4, 9, 9, 9, 9, 0], "\nLSRR: \t<9>"), ([137, 3, 4, 0], "\nSSRR: \t(truncated route)\n"), ([137, 255, 4, 0], "\nSSRR: \t(truncated route)\n"),
        ([7, 200, 200, 0], ""), ([1, 1, 1, 7], "\nNOP\nNOP\nNOP"),
    ] as [([UInt8], String)]) func options(_ options: [UInt8], _ text: String) {
        var run = Run()
        run.receive(run.send(), options: options)
        // (The options' length isn't in what ping expects.)
        #expect(run.text() == "64 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=0.000 ms\nwrong total length \(84 + options.count) instead of 84\(text)\n")
    }

    @Test func `the same route again`() {
        var run = Run()
        let route: [UInt8] = [7, 7, 8, 9, 9, 9, 9, 0]
        run.receive(run.send(), options: route)
        _ = run.text()
        run.receive(run.send(), options: route)
        #expect(run.text().hasSuffix("instead of 84\t(same route)\n"))
    }

    /// Whatever comes in, nothing is read that isn't there.
    @Test func `packets of noise`() {
        var run = Run { $0.showsEverything = true }
        let request = run.send()
        var state: UInt64 = 1
        func random() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 56)
        }
        for _ in 0..<20000 {
            var bytes = (0..<(20 + Int(random()) % 100)).map { _ in random() }
            // Half of them for this run.
            if random() & 1 == 0, bytes.count >= 80 {
                let start = Int(bytes[0] & 15) * 4
                if start >= 20, start + 8 <= bytes.count { for index in 0..<min(8, request.count) { bytes[start + index] = index == 0 ? 0 : request[index] } }
            }
            _ = run.session.receive(bytes.span.bytes, Envelope(from: Endpoint(IPAddress(ipv4: 1)), arrival: 1), now: 2, run.wallTime) { _ in [] }
            run.session.output = []
        }
    }
}
