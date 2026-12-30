import Darwin
import SwingCommand
import Testing

struct EchoSocketTests {
    /// (A raw socket is root's.)
    @Test(.enabled(if: getuid() != 0, "root may have any socket")) func `a socket that isn't given says why`() {
        let isThere = EchoSocket(isRoot: true) != nil, error = errno
        #expect(!isThere && error == EPERM)
    }

    /// Programs started meanwhile don't get it.
    @Test func `one that is stays in the process`() {
        guard let socket = EchoSocket(isRoot: false) else {
            Issue.record("no socket: \(errno)")
            return
        }
        let flags = fcntl(socket.descriptor, F_GETFD)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0)
    }
}

struct ArgumentsTests {
    private static func read(_ line: String, stopsAtOperand: Bool = false, isRoot: Bool = false) -> Arguments {
        Arguments(line.split(separator: " ").map(String.init), stopsAtOperand: stopsAtOperand, isRoot: isRoot)
    }

    @Test func `spelled for the parser`() {
        let arguments = Self.read("-qc4 host -i .5 -Rv -Pin --apple-t")
        #expect(arguments.options == ["--quiet", "--count=4", "--interval=.5", "--verbose", "--apple-time"])
        #expect(arguments.operands == ["host"] && arguments.end == .complete)
        #expect(Self.read("host -q", stopsAtOperand: true).operands == ["host", "-q"])
    }

    /// IPv6 by its option or its address, before anybody is asked for a name's; its interfaces have names.
    @Test func families() {
        for (line, isIPv6, isPlainly) in [("h", nil, false), ("-6 h", true, true), ("-6 -4 h", false, false), ("::1", nil, true), ("-4 ::1", false, false), ("fe80::1%en0", nil, true), ("a:b", nil, false), ("1.2.3.4", nil, false)] as [(String, Bool?, Bool)] {
            let arguments = Self.read(line)
            #expect(arguments.isIPv6 == isIPv6 && arguments.isPlainlyIPv6 == isPlainly && arguments.options.isEmpty && arguments.end == .complete, "\(line)")
        }
        #expect(Self.read("-I en0 ff02::1").options == ["--multicast-interface-name=en0"])
        #expect(Self.read("-I 1.2.3.4 224.0.0.1").options == ["--multicast-interface=1.2.3.4"])
        #expect(Self.read("-c1 -Mt -r ::1").onlyIPv4 == "M" && Self.read("-c1 -Pin ::1").onlyIPv4 == "P" && Self.read("-c1 -v ::1").onlyIPv4 == nil)
    }

    @Test func `what only root may`() {
        #expect(Self.read("-c4 -f -Z").end != .complete && Self.read("-c4 -f -Z").options == ["--count=4"])
        #expect(Self.read("-c4 -f", isRoot: true).options == ["--count=4", "--flood"])
    }

    @Test func `the first thing that's wrong ends it`() {
        #expect(Self.read("-q -Z -c4").end == .unreadable("invalid option -- Z"))
        #expect(Self.read("-Mt -Mx -c4").options == ["--timestamp"])
        #expect(Self.read("-k nope -c4").options.isEmpty)
    }
}
