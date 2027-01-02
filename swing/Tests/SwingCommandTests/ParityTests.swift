import BytesTesting
import BytesTestSupport
import Darwin
import SwingCommand
import Testing

/// Command lines given to ping and to swing: the same text, the same errors, the same exit code. Only times and the numbers of processes differ.
struct ParityTests {
    private static let ping = "/sbin/ping", swing = Program.built("swing", beside: #dsohandle)

    /// (`h` isn't a host: what's wrong comes before anybody looks for it.)
    private static let refused: [String] = [
        // Values.
        "-c 0 h", "-c x -f h", "-f h", "-c 1 -f h", "-i 0.001 h", "-i 1x h", "-l 3 h", "-l x h", "-M q h", "-M '' h", "-c '' h", "-m 256 h", "-T 300 h", "-t 0 h", "-t 4000 h", "-t 5x -c1 127.0.0.1", "-W x h", "-W inf h",
        "-i nan h", "-i -inf h", "-z foo h", "-z 256 h", "-k foo h", "-K foo h", "-k 5x h", "-s x h", "-s 1e3 h", "-h 0 h", "-h x h", "-c -1 h", "-I x h",
        // Sizes.
        "-s 70000 127.0.0.1", "-s 65508 127.0.0.1", "-G 5 -g 9 127.0.0.1", "-g 9 127.0.0.1", "-h 3 127.0.0.1", "-G 9 -s 8 127.0.0.1", "-G 65508 127.0.0.1", "-M t -s 65500 127.0.0.1",
        // What doesn't go together, or isn't there.
        "-I 1.2.3.4 127.0.0.1", "-L 127.0.0.1", "-T 3 127.0.0.1", "-b nope h", "-S 1.2.3.4 127.0.0.1", "-M t -M m 127.0.0.1", "-p xyz 127.0.0.1",
        // The command line itself.
        "", "--apple h", "--apple-print h", "--nope h", "--apple-time=3 h", "-c", "a b", "-Z h", "-q- 127.0.0.1", "-qZ h", "127.0.0.1 -c",
    ]

    private static let answered: [String] = [
        "-c 1 127.0.0.1", "-t 5x -c1 127.0.0.1", "-W nan -c 1 127.0.0.1", "-c1 127.1", "-c1 0x7f000001", "127.0.0.1 -c 1", "127.0.0.1 -c1 -q", "-c1 -- 127.0.0.1", "-oq 127.0.0.1", "-o 127.0.0.1",
        "-z ef -c 1 127.0.0.1", "-z af43 -D -c 1 127.0.0.1", "-z 4 -c 1 -S 127.0.0.1 127.0.0.1", "-c 1 -r 127.0.0.1", "-c 1 -d -C -n -v -R -P in 127.0.0.1", "-b lo0 -c 1 127.0.0.1", "-B lo0 -c 1 127.0.0.1",
        "-S 127.0.0.1 -c 1 localhost", "-S localhost -c 1 localhost", "-c 3 -i 0.05 -a 127.0.0.1",
        "-k VO -K sendmsg -c 1 127.0.0.1", "-K VO -k recvmsg -c 2 -i 0.05 127.0.0.1", "-K RD -k BK_SYS -k sendmsg -k recvmsg -c 1 127.0.0.1", "-k recvmsg -c 1 127.0.0.1",
        "-s 8184 -c 1 127.0.0.1", "-s 4294967300 -c 1 127.0.0.1", "-s 0 -c 1 127.0.0.1", "-s 7 -c 1 127.0.0.1", "-s 8 -c 1 127.0.0.1", "-s 15 -c 1 127.0.0.1", "-s 16 -c 1 127.0.0.1", "-s 0x10 -c 0x1 127.0.0.1",
        "-s 010 -c +1 127.0.0.1", "-G 9 -s 56 -i 0.01 127.0.0.1", "-G 12 -g 4 -h 4 -c 2 -i 0.01 127.0.0.1", "-G 30 -g 20 -h 4 -i 0.01 127.0.0.1",
        "--apple-print-r -c 1 127.0.0.1", "--apple-print-i -c 1 127.0.0.1", "--apple-t -c 1 127.0.0.1", "--apple-connect -c 1 127.0.0.1",
        "--apple-connect --apple-time --apple-print-id --apple-print-request -c 2 -i 0.05 127.0.0.1",
        "-p 0aff -c 1 -s 20 127.0.0.1", "-p abc -c 1 127.0.0.1", "-p 000102030405060708090a0b0c0d0e0f1011 -c 1 127.0.0.1", "-p ff -q -c 1 127.0.0.1", "-p f -s 4 -c 1 127.0.0.1",
    ]

    /// Nobody answers: too large for the interface, not a kind that's answered, or not this machine.
    private static let unanswered: [String] = [
        "-W -5 -c 1 127.0.0.2", "-W 0 -c 1 127.0.0.2", "-W 100 -c 1 127.0.0.2", "-D -s 65507 -c 1 -W 50 127.0.0.1", "-s -1 -c 1 -W 50 127.0.0.1", "-s -9 -c 1 -W 50 127.0.0.1", "-g 1 -G 2 -c 1 -i 0.05 -W 50 127.0.0.2",
        "-M m -c 1 -W 50 127.0.0.1", "-M time -q -c 1 -W 50 127.0.0.1", "-Mt -c 1 -W 50 --apple-print-request 127.0.0.1", "-c 3 -i 0.05 -A -W 50 127.0.0.2", "-c 3 -i 0.05 -A -q -W 50 127.0.0.2",
        "-c 3 -i 0.05 --apple-time -W 50 127.0.0.2",
    ]

    /// Beyond this machine, or a second long.
    private static let far: [String] = [
        "-t 1 -q -i 0.4 127.0.0.2", "-b en0 -c 1 127.0.0.1", "nohost.invalid", "-S nohost.invalid 127.0.0.1", "-G 65508 -g 3 nohost.invalid", "-c 1 -W 50 224.0.0.1", "-c 1 -W 50 -L -T 1 -I 127.0.0.1 224.0.0.1", "-c 1 -W 50 255.255.255.255",
        "-c 1 -r -W 50 8.8.8.8", "-m 1 -c 1 -W 900 8.8.8.8", "-m 1 -c 1 -W 900 -n 8.8.8.8", "-m 1 -c 1 -W 900 -Q 8.8.8.8", "-c 1 -q www.apple.com",
    ]

    /// Without what's different from run to run, and with one name for both.
    private static func plain(_ text: String) -> String {
        text.replacing("swing", with: "ping").replacing(#/= [-\d.\/na]+ ms/#, with: "= STATISTICS").replacing(#/time=-?\d+\.\d{3} ms/#, with: "time=T").replacing(#/icmp_id=\d+/#, with: "icmp_id=I")
            .replacing(#/\d\d:\d\d:\d\d\.\d{6} /#, with: "CLOCK ").replacing(#/ [0-9a-f]{4}(?=   0 0000  )/#, with: " ID").replacing(#/(0000  [0-9a-f]{2}  [0-9a-f]{2}) [0-9a-f]{4}/#) { "\($0.1) SUM" }
            .replacing(#/ttl=\d+/#, with: "ttl=N")
    }

    /// Bells are written past ping's buffer, and so before the text that they belong to.
    private static func split(_ text: String) -> (text: String, bells: Int) { (text.filter { $0 != "\u{7}" }, text.count { $0 == "\u{7}" }) }

    /// - Parameter line: Arguments with spaces between them; `''` is an empty one.
    private static func compare(_ line: String) throws {
        let arguments = line.split(separator: " ").map { $0 == "''" ? "" : String($0) }
        let ping = try Program(Self.ping, arguments), swing = try Program(#require(swing), arguments)
        let expected = ping.finish(), result = swing.finish()
        #expect(result.exitCode == expected.exitCode && result.exitCode != Program.hung)
        #expect(plain(result.errors) == plain(expected.errors))
        #expect(split(plain(result.output)) == split(plain(expected.output)))
    }

    @Test(arguments: refused) func `what's wrong`(line: String) throws { try Self.compare(line) }
    @Test(arguments: answered) func answers(line: String) throws { try Self.compare(line) }
    @Test(arguments: unanswered) func `no answers`(line: String) throws { try Self.compare(line) }
    @Test(.enabled(if: getenv("SWING_NETWORK") != nil, "SWING_NETWORK=1 to use the network"), arguments: far) func `the world`(line: String) throws { try Self.compare(line) }

    /// swing's own: ping refuses both.
    @Test func `help and version`() throws {
        let program = try #require(Self.swing)
        for (arguments, output) in [(["--version"], "swing \(SwingVersion.version) (\(SwingVersion.build))\n"), (["-q", "h", "--version", "-Z"], "swing \(SwingVersion.version) (\(SwingVersion.build))\n"), (["--help"], "Usage: swing [options] host\n")] {
            let result = try Program.run(program, arguments)
            #expect(result.exitCode == 0 && result.errors.isEmpty && result.output.hasPrefix(output))
        }
        // What's wrong before it comes first.
        #expect(try Program.run(program, ["-c", "x", "--version"]).exitCode == EX_USAGE)
    }

    @Test func signals() throws {
        let program = try Program(#require(Self.swing), ["-i", "0.01", "127.0.0.1"])
        #expect(program.wait(for: "icmp_seq=3 "))
        program.send(SIGINFO)
        // (One can be on its way: not always all of them.)
        #expect(program.wait(for: "packets received (", inErrors: true))
        program.send(SIGINT)
        let result = program.finish()
        #expect(result.exitCode == 0 && result.output.contains("% packet loss\nround-trip min/avg/max/stddev = "))
        #expect(result.errors.contains(#/^\r\d+/\d+ packets received \([\d.]+%\) [\d.]+ min / [\d.]+ avg / [\d.]+ max\n$/#))
        // Nothing has come: 2.
        let other = try Program(#require(Self.swing), ["127.0.0.2"])
        #expect(other.wait(for: "data bytes\n"))
        other.send(SIGINT)
        #expect(other.finish().exitCode == 2)
    }

    /// It ends with the program that reads it, and doesn't go on for nobody.
    @Test func `nobody reads`() throws {
        let result = try Program.run("/bin/sh", ["-c", "'\(#require(Self.swing))' -i 0.01 127.0.0.1 | head -1"])
        #expect(result.output == "PING 127.0.0.1 (127.0.0.1): 56 data bytes\n" && result.exitCode == 0)
    }

    /// Started without standard output, it doesn't take its socket for it.
    @Test(.timeLimit(.minutes(1))) func `no output at all`() throws {
        let program = try Program("/bin/sh", ["-c", "exec '\(#require(Self.swing))' 127.0.0.1 >&-"])
        var kinds: [Int32: Int32] = [:]
        // (The shell has none of its own.)
        while !kinds.values.contains(PROX_FDTYPE_SOCKET) { kinds = OpenSockets.kinds(in: program.identifier) }
        #expect(kinds[STDOUT_FILENO] == PROX_FDTYPE_VNODE)
        // (Which it may not be ready for yet: then it just ends.)
        program.send(SIGINT)
        _ = program.finish()
    }

    /// An output that has been set not to block, and is full: what's written waits, signals are taken, and nothing is lost.
    @Test func `an output that doesn't block`() throws {
        let script = #"""
        use strict; use Fcntl;
        pipe(my $output, my $full) or die; pipe(my $errors, my $error) or die;
        fcntl($full, F_SETFL, fcntl($full, F_GETFL, 0) | O_NONBLOCK) or die;
        1 while syswrite($full, "." x 4096);
        my $isRun = $ARGV[1] eq "-i";
        sysread($output, my $room, 4096) if $isRun;
        my $swing = fork;
        if (!$swing) { open(STDOUT, ">&", $full); open(STDERR, ">&", $error); exec @ARGV or die }
        close $error; close $full;
        # Its count stands still once it waits. (Until the run begins it doesn't hear.)
        for (my ($count, $last) = (0, ""); $isRun && $count < 300;) {
            kill INFO => $swing;
            vec(my $set = "", fileno $errors, 1) = 1;
            select($set, undef, undef, 0.001) or next;
            sysread($errors, my $said, 4096) or die "it's over";
            $count = $said eq $last ? $count + 1 : 0;
            $last = $said;
        }
        kill INT => $swing if $isRun;
        while (sysread($output, my $bytes, 65536)) { print $bytes }
        waitpid $swing, 0;
        exit $? >> 8;
        """#
        let result = try Program.run("/usr/bin/perl", ["-e", script, #require(Self.swing), "-i", "0.002", "-c", "300", "127.0.0.1"])
        let replies = result.output.matches(of: #/icmp_seq=(\d+) /#).compactMap { Int($0.output.1) }, count = result.output.firstMatch(of: #/, (\d+) packets received/#).flatMap { Int($0.output.1) }
        #expect(result.exitCode == 0 && result.errors.isEmpty && replies.count > 40 && replies == Array(0..<replies.count) && replies.count == count)
        // And before there's a run.
        let help = try Program.run("/usr/bin/perl", ["-e", script, #require(Self.swing), "--help"])
        #expect(try help.exitCode == 0 && help.output.drop { $0 == "." } == Program.run(#require(Self.swing), ["--help"]).output)
    }

    @Test func `what the system doesn't give is what's told of`() throws {
        // The fourth descriptor is the socket's, the next two are the queues'. (With three no program starts.)
        for limit in [4, 5] {
            let result = try Program.run("/bin/sh", ["-c", "ulimit -n \(limit); exec '\(#require(Self.swing))' -c 1 127.0.0.1"])
            #expect(result.errors == "swing: kqueue: Too many open files\n" && result.output == "" && result.exitCode == EX_OSERR)
        }
        #expect(try Program.run("/bin/sh", ["-c", "ulimit -n 6; exec '\(#require(Self.swing))' -c 1 127.0.0.1"]).exitCode == 0)
    }

    @Test func `options end at the host`() throws {
        for path in try [Self.ping, #require(Self.swing)] {
            let result = try Program.run(path, ["127.0.0.1", "-c", "1"], environment: ["POSIXLY_CORRECT": "1"])
            #expect(result.exitCode == EX_USAGE && Self.plain(result.errors).hasPrefix("usage: ping [-AaDdfnoQqRrv]"), "\(path)")
        }
    }
}
