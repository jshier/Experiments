import BytesTestSupport
import Darwin
import SwingCommand
import Testing

/// swing's IPv6 beside ping6, which has other letters for some options: the same lines, but for what `ARCHITECTURE.md` lists.
struct IPv6ParityTests {
    private static let ping6 = "/sbin/ping6", swing = Program.built("swing", beside: #dsohandle)

    /// swing's options, and ping6's where they're others. (Its default size is 8 bytes. It never ends a sweep that has a count, and doesn't get 8,184 bytes back.)
    private static let answered: [(swing: String, ping6: String?)] = [
        ("-s 8 -c 1 ::1", "-c 1 ::1"), ("-c 2 -i 0.05 ::1", "-s 56 -c 2 -i 0.05 ::1"), ("-6 -c 1 localhost", "-s 56 -c 1 localhost"), ("-c 1 -s 7 ::1", nil), ("-c 1 -s 1 ::1", nil), ("-c 1 -s 15 ::1", nil),
        ("-c 1 -s 4000 ::1", nil), ("-c 1 -s 8 -q ::1", nil), ("-o -s 8 ::1", nil), ("-c 1 -s 8 fe80::1%lo0", nil), ("-c 1 -s 8 -S fe80::1%lo0 fe80::1%lo0", nil), ("-c 1 -s 8 -S ::1 ::1", nil),
        ("-p 0aff -s 20 -c 1 ::1", nil), ("-p 000102030405060708090a0b0c0d0e0f -s 40 -c 1 ::1", nil), ("-z 32 -s 8 -c 1 ::1", nil), ("-z 0 -s 8 -c 1 ::1", nil),
        ("-z ef -s 8 -c 1 ::1", "-z 184 -c 1 ::1"), ("-m 3 -s 8 -c 1 ::1", "-h 3 -c 1 ::1"), ("-b lo0 -s 8 -c 1 ::1", "-B lo0 -c 1 ::1"), ("-C -d -n -s 8 -c 1 ::1", nil),
        ("-K VO -k recvmsg -s 8 -c 1 ::1", nil), ("-K RD -k BK_SYS -k sendmsg -k recvmsg -s 8 -c 1 ::1", nil), ("-a -s 8 -c 2 -i 0.05 ::1", "-r -c 2 -i 0.05 ::1"),
        ("--apple-connect -s 8 -c 1 ::1", nil), ("--apple-time --apple-print-id --apple-print-req -s 8 -c 2 -i 0.05 ::1", nil),
    ]

    /// (The class that an answer has in this system isn't always the same, for either.)
    private static func plain(_ text: String) -> String {
        text.replacing("ping6 statistics", with: "ping statistics").replacing("std-dev", with: "stddev").replacing(#/= [-\d.\/na]+ ms/#, with: "= STATISTICS").replacing(#/time=-?\d+\.\d{3} ms/#, with: "time=T")
            .replacing(#/icmp_id=\d+/#, with: "icmp_id=I").replacing(#/sotc=\d/#, with: "sotc=N").replacing(#/\d\d:\d\d:\d\d\.\d{6} /#, with: "CLOCK ")
    }

    private static func run(_ line: String) throws -> Program.Result { try Program.run(#require(swing), line.split(separator: " ").map(String.init)) }

    /// (Bells are written past ping6's buffer, and so before the text that they belong to.)
    private static func split(_ text: String) -> (text: String, bells: Int) { (text.filter { $0 != "\u{7}" }, text.count { $0 == "\u{7}" }) }

    @Test(arguments: answered) func answers(_ lines: (swing: String, ping6: String?)) throws {
        let expected = try Program.run(Self.ping6, (lines.ping6 ?? lines.swing).split(separator: " ").map(String.init)), result = try Self.run(lines.swing)
        #expect(result.exitCode == 0 && expected.exitCode == 0 && result.errors.isEmpty)
        // (It says so of others' answers that came before it had asked for hop limits.)
        #expect(expected.errors.replacing("ping6: failed to get receiving hop limit\n", with: "").isEmpty)
        #expect(Self.split(Self.plain(result.output)) == Self.split(Self.plain(expected.output)))
    }

    @Test func `which of the two`() throws {
        // A name that has both is IPv4's unless told otherwise, and so is what `-4` says is.
        #expect(try Self.run("-c 1 localhost").output.hasPrefix("PING localhost (127.0.0.1): 56 data bytes\n"))
        #expect(try Self.run("-6 -4 -c 1 localhost").output.hasPrefix("PING localhost (127.0.0.1): 56 data bytes\n"))
        for (line, host) in [("-4 ::1", "::1"), ("-6 127.0.0.1", "127.0.0.1"), ("-6 -S 127.0.0.1 ::1", "127.0.0.1")] {
            let result = try Self.run(line)
            #expect(result.errors == "swing: cannot resolve \(host): Unknown host\n" && result.output.isEmpty && result.exitCode == EX_NOHOST, "\(line)")
        }
        #expect(try Self.run("fe80::1%nope").errors == "swing: cannot resolve fe80::1%nope: no such interface\n")
        #expect(try Self.run("fe80::1%nope").exitCode == EX_NOHOST)
    }

    @Test(arguments: [
        ("-M t ::1", "-M: not an option for IPv6"), ("-r ::1", "-r: not an option for IPv6"), ("-R -D ::1", "-R: not an option for IPv6"), ("::1 -D", "-D: not an option for IPv6"),
        ("-6 -P in localhost", "-P: not an option for IPv6"), ("-s 65528 ::1", "packet size too large: 65528 > 65527"), ("-I lo0 ::1", "-I, -L, -T flags cannot be used with unicast destination"),
        ("-I nope ff02::1", "invalid multicast interface: `nope'"), ("-I 127.0.0.1 ff02::1", "invalid multicast interface: `127.0.0.1'"), ("-T 256 ff02::1", "invalid multicast TTL: `256'"),
    ]) func `what's wrong`(_ line: String, _ message: String) throws {
        let result = try Self.run(line)
        #expect(result.errors == "swing: \(message)\n" && result.output.isEmpty && result.exitCode == EX_USAGE)
    }

    /// The largest that the system takes; and each size of a sweep is sent as often as asked for, and then it ends.
    @Test func `sizes`() throws {
        let result = try Self.run("-G 10 -g 6 -h 2 -c 2 -i 0.01 ::1")
        let expected = (0..<6).map { "\(14 + $0 / 2 * 2) bytes from ::1, icmp_seq=\($0) hlim=64\($0 < 2 ? "" : " time=T")\n" }.joined()
        #expect(try Self.run("-s 8184 -c 1 ::1").output.contains("\n8192 bytes from ::1, icmp_seq=0 hlim=64 time="))
        #expect(result.exitCode == 0 && Self.plain(result.output).hasPrefix("PING6(40+8+[6...10] bytes) ::1 --> ::1\n\(expected)\n--- ::1 ping statistics ---\n6 packets transmitted, 6 "))
    }

    /// Nobody else's packets: two runs at once, each of which the system tells of the other's answers.
    @Test func `beside another run`() throws {
        let programs = try (0..<4).map { _ in try Program(#require(Self.swing), ["-c", "20", "-i", "0.005", "::1"]) }
        for program in programs {
            let result = program.finish()
            #expect(result.exitCode == 0 && result.errors.isEmpty && result.output.split(separator: "\n").count(where: { $0.hasPrefix("64 bytes from ::1, icmp_seq=") }) == 20)
            #expect(result.output.contains("20 packets transmitted, 20 packets received, 0.0% packet loss"))
        }
    }

    /// Beyond this machine: a name that has only IPv6 addresses, a router's error, and everybody on the network.
    @Test(.enabled(if: getenv("SWING_NETWORK") != nil, "SWING_NETWORK=1 to use the network")) func `the world`() throws {
        #expect(try Self.run("-c 1 -W 2000 ipv6.google.com").output.hasPrefix("PING6(104=40+8+56 bytes) "))
        #expect(try Self.run("-m 1 -c 1 -W 2000 2001:4860:4860::8888").output.contains(": Time to live exceeded\nVr TC  Flow Plen Nxt Hlim\n 6 "))
        #expect(try Self.run("-c 1 -W 500 -I en0 ff02::1").output.contains("%en0, icmp_seq=0 hlim=64 "))
    }
}
