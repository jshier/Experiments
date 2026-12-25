import SwerfCommand
import SwerfCore
import Testing

/// A command line as `getopt_long` reads it.
struct ArgumentsTests {
    private static func read(_ line: String) -> Arguments { Arguments(line.split(separator: " ").map(String.init)) }

    @Test(arguments: [
        // A value joined to its name, or the next argument, whatever it looks like.
        ("--port=5 --port 6 -p7 -p 8 -p -9", "--port=5 --port=6 --port=7 --port=8 --port=-9"),
        ("-p=5 --title= --title=a=b", "--port==5 --title= --title=a=b"),
        // Letters together, the last with a value.
        ("-uVP4 -uP 4 -VJ", "--udp --verbose --parallel=4 --udp --parallel=4 --verbose --json"),
        // The rest of an argument is the value, letters of options or not.
        ("-Tuv -u", "--title=uv --udp"),
        // Unique beginnings; a whole name that's also a beginning; two names of one option.
        ("--par 4 --bit 1 --ban 2 --bidir --bind x --bind-dev y", "--parallel=4 --bitrate=1 --bitrate=2 --bidir --bind=x --bind-dev=y"),
        ("--json --json-stream --json-stream-f", "--json --json-stream --json-stream-full-output"),
        // Values that may be left out are never the next argument.
        ("--debug --debug=2 -d 3 --timestamps --timestamps=%s", "--debug=4 --debug=2 --debug=4 --timestamps=%c --timestamps=%s"),
        // What's no option is passed over, until there are no more options.
        ("a -u - b -V -- -R", "--udp --verbose"),
        // One name for several.
        ("-4 --version6 --dscp ef --bandwidth 3", "--family=4 --family=6 --tos=dscp:ef --bitrate=3"),
        // A device with a host, but not in an address that needs one.
        ("-c host%en0 -B fe80::1%en0", "--client=host --bind-dev=en0 --bind=fe80::1%en0"),
        // Without SCTP, a value for nothing.
        ("-X 5 -u", "--udp"),
        ("-c a -c b -s", "--client=a --client=b"),
    ]) func options(line: String, expected: String) {
        #expect(Self.read(line).options.map { $0.trimmingSuffix(" ") } == expected.split(separator: " ").map(String.init))
    }

    @Test(arguments: [
        ("-u", .complete), ("", .complete), ("-u -- --nope", .complete),
        ("--nope", .unreadable("unrecognized option `--nope'")), ("--nope=1", .unreadable("unrecognized option `--nope=1'")),
        ("--b 1", .unreadable("option `--b' is ambiguous")), ("--vers", .unreadable("option `--vers' is ambiguous")),
        ("--udp=1", .unreadable("option `--udp' doesn't allow an argument")), ("--port", .unreadable("option `--port' requires an argument")),
        ("-p", .unreadable("option requires an argument -- p")), ("-up", .unreadable("option requires an argument -- p")), ("-uq", .unreadable("invalid option -- q")),
        // Whatever comes first ends it.
        ("-v --nope", .version), ("-uh -v", .help), ("--help", .help), ("-s -c x --nope", .failure(.clientAndServer)), ("-c x -s", .failure(.clientAndServer)),
        ("-R --bidir -v", .failure(.reverseAndBidirectional)), ("--bidir -R", .failure(.reverseAndBidirectional)), ("-R -R", .complete), ("-A 1", .failure(.notImplemented)),
    ] as [(String, Arguments.End)]) func ends(line: String, expected: Arguments.End) { #expect(Self.read(line).end == expected) }

    /// Any bytes: read to an end.
    @Test func `odd arguments`() {
        for arguments in [["-"], ["--"], ["--="], ["-é"], ["--é=é"], ["-p", ""], ["-c", ""], ["-c", "%"], ["-c", "%%a"], [""], ["-\u{0}"]] {
            _ = Arguments(arguments)
        }
        #expect(Arguments(["-c", ""]).options == ["--client="])
        #expect(Arguments(["-c", "%"]).options == ["--client=%"])
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self }
}

/// What the options mean.
struct InvocationTests {
    private static func read(_ line: String) throws -> Invocation {
        try Invocation(Arguments(line.split(separator: " ").map(String.init)).options) { nil }
    }

    private static func settings(_ line: String) throws -> TestSettings {
        guard case let .client(_, settings, _) = try read("-c x " + line).role else { throw NoClient() }
        return settings
    }

    private struct NoClient: Error {}

    @Test func defaults() throws {
        #expect(try Self.settings("") == TestSettings())
        var datagrams = TestSettings()
        (datagrams.isDatagrams, datagrams.blockByteCount, datagrams.rate) = (true, 0, 1 << 20)
        #expect(try Self.settings("-u") == datagrams)
    }

    @Test func `sizes in 1024s, rates in 1000s`() throws {
        #expect(try Self.settings("-n 2M").byteCount == 2 << 20)
        #expect(try Self.settings("-k 3k").blockCount == 3072)
        #expect(try Self.settings("-l 64K -w 1.5M").blockByteCount == 65536)
        #expect(try Self.settings("-w 1.5M").windowByteCount == 3 << 19)
        #expect(try Self.settings("-b 1.5M").rate == 1_500_000)
        let burst = try Self.settings("-u -b 2G/10")
        #expect(burst.rate == 2_000_000_000 && burst.burst == 10)
        #expect(try Self.settings("--fq-rate 7k").pacingRate == 7000)
    }

    /// A test ends one way: by time unless it's by amount.
    @Test func `how it ends`() throws {
        #expect(try Self.settings("-t 3 -O 2").duration == 3 && Self.settings("-t 3 -O 2").omission == 2)
        #expect(try Self.settings("-t 0").duration == 0)
        #expect(try Self.settings("-n 1").duration == 0 && Self.settings("-k 1").duration == 0)
        for line in ["-t 1 -n 1", "-t 1 -k 1", "-n 1 -k 1"] { #expect(throws: ParameterFailure.self) { try Self.settings(line) } }
    }

    @Test func `what goes to the server`() throws {
        var expected = TestSettings()
        expected.streamCount = 4
        expected.direction = .bidirectional
        expected.hasNoDelay = true
        expected.segmentByteCount = 500
        expected.trafficClass = 0xB8
        expected.title = "t"
        expected.extraData = "e"
        expected.getsServerOutput = true
        expected.repeatsPayload = true
        expected.isZeroCopy = true
        #expect(try Self.settings("-P 4 --bidir -N -M 500 --dscp ef -T t --extra-data e --get-server-output --repeating-payload -Z") == expected)
        #expect(try Self.settings("-R").direction == .reverse && Self.settings("-u --udp-counters-64bit").uses64BitCounters)
    }

    @Test func `a server`() throws {
        let invocation = try Self.read("-s -p 99 -1 -D -B 127.0.0.1 --idle-timeout 5 --server-max-duration 6 --server-bitrate-limit 3M/7 -I pid --logfile log")
        guard case let .server(options, authorization) = invocation.role else {
            Issue.record("no server")
            return
        }
        #expect(options.port == 99 && options.end.host == "127.0.0.1" && options.idleTimeout == 5 && options.maximumDuration == 6)
        #expect(options.maximumRate == 3_000_000 && options.rateInterval == 7 && authorization == nil)
        #expect(invocation.isOneOff && invocation.isDaemon && invocation.processFile == "pid" && invocation.logFile == "log")
    }

    @Test func reports() throws {
        #expect(try Self.read("-c x").report.json == nil && Self.read("-c x -J").report.json == .whole)
        #expect(try Self.read("-c x --json-stream").report.json == .stream && Self.read("-c x --json-stream --json-stream-full-output").report.json == .streamAndWhole)
        #expect(try Self.read("-c x -f M -V").report.unit == "M" && Self.read("-c x -f M -V").report.isVerbose)
        #expect(try Self.read("-c x -J -f M -V -d").warnings.count == 3 && Self.read("-c x").warnings.isEmpty)
        for (option, level) in [("", 0), ("-d", 4), ("--debug=2", 2), ("--debug=0", 1), ("--debug=-3", 4)] { #expect(try Self.read("-c x " + option).report.debugLevel == level) }
    }

    @Test func `numbers and what follows them`() throws {
        for (text, value) in [("12", 12), ("12ab", 12), ("ab", 0), ("", 0), (" -7", -7), ("4294967297", 1)] { #expect(Values.integer(text) == value) }
        for (text, value) in [("1", 1), ("1.5k", 1536), ("2K", 2048), ("1m", 0x1p20), ("1G", 0x1p30), ("1t", 0x1p40)] as [(String, Double)] {
            #expect(try Values.scaled(text, kilo: 1024) == value)
        }
        for text in ["", " ", "x", ".k", "1q", "1 k"] { #expect(throws: ParameterFailure.self) { try Values.scaled(text, kilo: 1024) } }
        for (text, value) in [("52", 52), ("064", 52), ("0x34", 52), ("dscp:af11", 0x28), ("dscp:EF", 0xB8), ("dscp:63", 252), ("255", 255)] { #expect(try Values.trafficClass(text) == value) }
        for text in ["256", "-1", "", "dscp:64", "dscp:nope", "dscp:3x"] { #expect(throws: ParameterFailure.self) { try Values.trafficClass(text) } }
    }
}
