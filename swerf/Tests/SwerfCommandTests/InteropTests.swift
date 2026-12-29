import BytesJSON
import BytesTesting
import BytesTestSupport
import Darwin
import Foundation
import SwerfTestSupport
import Testing

/// Whole tests between the programs: iperf3 at either end, and swerf at both.
@Suite(.lightNetworkTurns, .ownThreads(timeLimit: .minutes(1)), .enabled(if: Programs.iperf3 != nil, "needs iperf3 (brew install iperf3)"))
struct InteropTests {
    /// Which program is the client, and which the server.
    enum Pair: CaseIterable {
        case swerfToIperf3, iperf3ToSwerf, swerfToSwerf

        func paths() throws -> (client: String, server: String) {
            let iperf3 = try #require(Programs.iperf3), swerf = try #require(Programs.swerf)
            return switch self {
            case .swerfToIperf3: (swerf, iperf3)
            case .iperf3ToSwerf: (iperf3, swerf)
            case .swerfToSwerf: (swerf, swerf)
            }
        }
    }

    struct Outcome {
        var client: Program.Result, server: Program.Result
        var json: JSONValue = .null
    }

    /// Runs a one-off server, and a client against it.
    ///
    /// - Parameter isJSON: Whether the client reports as JSON.
    private func run(_ client: String, _ server: String, _ arguments: [String], serverArguments: [String] = [], environment: [String: String] = [:], isJSON: Bool = true) throws -> Outcome {
        let port = try #require(Socket.freePort())
        let listening = try Program(server, ["-s", "-1", "-p", "\(port)", "-B", "127.0.0.1", "--forceflush"] + serverArguments)
        try #require(listening.wait(for: "Server listening on \(port)"))
        let result = try Program.run(client, ["-c", "127.0.0.1", "-p", "\(port)"] + (isJSON ? ["-J"] : []) + arguments, environment: environment)
        var outcome = Outcome(client: result, server: listening.finish())
        if isJSON { outcome.json = try JSONValue(json: Array(result.output.utf8).span.bytes) }
        return outcome
    }

    /// What a mode is, and what must be true of its bytes.
    struct Mode: CustomTestStringConvertible {
        var arguments: String
        /// The least that's received.
        var byteCount = 0
        var testDescription: String { arguments }
    }

    private static let commands = [
        Mode(arguments: "-n 4M", byteCount: 4 << 20), Mode(arguments: "-n 4M -R", byteCount: 4 << 20), Mode(arguments: "-n 4M --bidir", byteCount: 4 << 20),
        Mode(arguments: "-k 100 -l 3000 -P 3", byteCount: 300_000), Mode(arguments: "-k 100 -l 3000 -P 3 -R", byteCount: 300_000), Mode(arguments: "-n 2M -P 2 --bidir"),
        Mode(arguments: "-n 2M -Z", byteCount: 2 << 20), Mode(arguments: "-n 2M -Z -R", byteCount: 2 << 20), Mode(arguments: "-n 1M -w 100k -N", byteCount: 1 << 20),
        Mode(arguments: "-n 1M -M 500 -S 32 --repeating-payload", byteCount: 1 << 20), Mode(arguments: "-t 1 -b 80M", byteCount: 9_000_000), Mode(arguments: "-t 1 -b 80M/10 -R", byteCount: 8_000_000),
        Mode(arguments: "-t 1 -O 1 -b 80M -P 2", byteCount: 18_000_000),
        Mode(arguments: "-u -k 300 -l 1000 -b 50M", byteCount: 250_000), Mode(arguments: "-u -t 1 -l 1000 -b 20M -R", byteCount: 1_800_000), Mode(arguments: "-u -t 1 -l 1000 -b 20M --bidir", byteCount: 1_800_000),
        Mode(arguments: "-u -k 200 -b 50M --udp-counters-64bit", byteCount: 1_000_000), Mode(arguments: "-u -t 1 -l 1000 -b 10M -P 3", byteCount: 3_000_000),
        Mode(arguments: "-u -t 1 -O 1 -l 1000 -b 10M", byteCount: 1_000_000), Mode(arguments: "-u -t 1 -l 1000 -b 10M -O 1 -R", byteCount: 1_000_000),
        Mode(arguments: "-u -t 1 -l 1000 -b 10M/20 --dont-fragment", byteCount: 1_000_000), Mode(arguments: "-n 1M --skip-rx-copy", byteCount: 1 << 20), Mode(arguments: "-n 1M --skip-rx-copy -R", byteCount: 1 << 20),
        Mode(arguments: "-n 1 -T title --extra-data more --get-server-output"),
    ]

    /// Every mode, both ways: it ends well, as much is received as there should be, and the reports have the same shape as iperf3's to itself.
    @Test(arguments: commands, Pair.allCases) func `whole tests`(_ mode: Mode, pair: Pair) throws {
        let (client, server) = try pair.paths(), arguments = mode.arguments.split(separator: " ").map(String.init)
        let outcome = try run(client, server, arguments)
        #expect(outcome.client.exitCode == 0 && outcome.server.exitCode == 0)
        // (iperf3 warns of datagrams that are larger than the buffer.)
        #expect(!outcome.client.errors.contains("error"), "\(outcome.client.errors)")
        #expect(!outcome.server.errors.contains("error"), "\(outcome.server.errors)")
        #expect(outcome.json["error"] == nil)
        let end = try #require(outcome.json["end"])
        let isDatagrams = arguments.contains("-u"), isBidirectional = arguments.contains("--bidir") && !isDatagrams
        let received = try #require(end["sum_received"]?["bytes"]?.integer), sent = try #require(end["sum_sent"]?["bytes"]?.integer)
        // (With an omitted part, each end counts from its own moment.)
        // (Both ways, it ends once either is done.)
        let most = try isBidirectional ? max(received, #require(end["sum_received_bidir_reverse"]?["bytes"]?.integer)) : received
        #expect(most >= Int64(mode.byteCount) * 95 / 100 && received <= (arguments.contains("-O") ? sent * 105 / 100 : sent), "\(received) of \(sent)")
        if isDatagrams {
            let sum = try #require(end["sum_received"]), lost = try #require(sum["lost_packets"]?.integer), count = try #require(sum["packets"]?.integer)
            #expect(count > 0 && lost >= 0 && lost < count / 5 && (sum["jitter_ms"]?.double).map { 0..<50 ~= $0 } == true)
        } else if arguments.contains("-n") || arguments.contains("-k"), !arguments.contains("-R"), !arguments.contains("--bidir"), pair == .swerfToSwerf {
            #expect(received == sent)
        }
    }

    /// `-n` and `-k` where the server sends: swerf's sends exactly what iperf3's does over one stream, whole blocks. (Over several iperf3's sends a few more, as each of
    /// its threads looks for itself.)
    @Test(arguments: ["-n 10000001 -l 3000", "-n 4M", "-k 1000 -l 3000"].flatMap { goal in ["-R", "-R -P 4", "--bidir", "--bidir -P 4"].map { "\(goal) \($0)" } }, Pair.allCases)
    func `so many, sent by the server`(command: String, pair: Pair) throws {
        let (client, server) = try pair.paths(), isWhole = command.contains("-n 4M"), block: Int64 = isWhole ? 128 << 10 : 3000
        let expected: Int64 = isWhole ? 4 << 20 : command.contains("-n") ? 10_002_000 : 3_000_000
        let outcome = try run(client, server, command.split(separator: " ").map(String.init))
        #expect(outcome.client.exitCode == 0 && outcome.server.exitCode == 0 && outcome.json["error"] == nil)
        let end = try #require(outcome.json["end"]), isBidirectional = command.contains("--bidir")
        let sent = try #require(end[isBidirectional ? "sum_sent_bidir_reverse" : "sum_sent"]?["bytes"]?.integer)
        let received = try #require(end[isBidirectional ? "sum_received_bidir_reverse" : "sum_received"]?["bytes"]?.integer)
        // (iperf3's client ends once either direction is done.)
        if pair == .iperf3ToSwerf, isBidirectional { #expect(sent <= expected) } else if pair == .swerfToIperf3 { #expect(sent >= expected && sent <= expected + 128 * block) } else { #expect(sent == expected) }
        // (swerf's is done with the last byte that was asked for, iperf3's with a whole block.)
        #expect(received <= sent && (received > expected - block || pair == .iperf3ToSwerf && isBidirectional), "\(received) of \(sent)")
        if isBidirectional {
            let own = try #require(end["sum_sent"]?["bytes"]?.integer)
            #expect(pair == .iperf3ToSwerf ? own <= expected + 128 * block : own == expected)
        }
    }

    // MARK: Reports as JSON

    /// The paths of every value there is: `end.streams[].sender.bytes`, with its kind.
    private static func paths(_ value: JSONValue, _ path: String = "", into result: inout Set<String>) {
        switch value {
        case let .object(object): for member in object.members { paths(member.value, "\(path).\(member.name)", into: &result) }
        case let .array(items): for item in items { paths(item, "\(path)[]", into: &result) }
        case .string: result.insert("\(path): text")
        case .integer, .double: result.insert("\(path): number")
        case .bool: result.insert("\(path): bool")
        case .null: result.insert("\(path): null")
        }
    }

    private static func paths(_ value: JSONValue) -> Set<String> {
        var result: Set<String> = []
        paths(value, into: &result)
        return result
    }

    @Test(arguments: [
        "-t 1", "-t 1 -R", "-t 1 --bidir", "-t 1 -P 2", "-n 1M -P 2 -R", "-t 1 -O 1", "-u -t 1", "-u -t 1 -R", "-u -t 1 --bidir -P 2", "-n 1M -T title --extra-data x", "-k 10 -w 100k -M 500 -S 4",
        "-t 1 --get-server-output", "-u -t 1 --get-server-output",
    ]) func `the same keys`(command: String) throws {
        // (Not faster than needed: only the keys matter.)
        let arguments = command.split(separator: " ").map(String.init) + (command.contains("-t") ? ["-b", "10M"] : []), iperf3 = try #require(Programs.iperf3), swerf = try #require(Programs.swerf)
        let expected = try Self.paths(run(iperf3, iperf3, arguments).json), own = try Self.paths(run(swerf, swerf, arguments).json)
        #expect(own.subtracting(expected).sorted() == [], "only swerf's")
        #expect(expected.subtracting(own).sorted() == [], "only iperf3's")
    }

    /// The server's own, and events one by one.
    @Test func `the same keys, of a server, and as a stream`() throws {
        var found: [[Set<String>]] = []
        for program in try [#require(Programs.iperf3), #require(Programs.swerf)] {
            var own: [Set<String>] = []
            let streamed = try run(program, program, ["-t", "1", "-b", "10M", "--json-stream"], isJSON: false)
            var names: [String] = [], paths: Set<String> = []
            for line in streamed.client.output.split(separator: "\n") {
                let event = try JSONValue(json: Array(line.utf8).span.bytes)
                names.append(event["event"]?.string ?? "")
                paths.formUnion(Self.paths(event).map { "\(names.last!) \($0)" })
            }
            own.append(paths)
            #expect(names.first == "start" && names.last == "end" && names.dropFirst().dropLast().allSatisfy { $0 == "interval" } && names.count >= 3)

            // A server that reports as JSON doesn't say when it listens: its client is told that nobody's there until then.
            let port = try #require(Socket.freePort()), server = try Program(program, ["-s", "-1", "-J", "-p", "\(port)"])
            while try Program.run(program, ["-c", "127.0.0.1", "-p", "\(port)", "-t", "1", "-b", "10M"]).errors.contains("Connection refused") {}
            try own.append(Self.paths(JSONValue(json: Array(server.finish().output.utf8).span.bytes)))
            found.append(own)
        }
        for (expected, own) in zip(found[0], found[1]) {
            #expect(own.subtracting(expected).sorted() == [], "only swerf's")
            #expect(expected.subtracting(own).sorted() == [], "only iperf3's")
        }
    }

    // MARK: Reports as text

    /// Numbers replaced, and how many blanks stand before them.
    private static func shape(_ text: String) -> [String] {
        var lines: [String] = []
        for line in Programs.plain(text).split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(line).replacing(#/[0-9a-z]{36}/#, with: "COOKIE").replacing(#/\d+(\.\d+)?(e[+-]\d+)?/#, with: "N").replacing(#/ +(?=N)/#, with: " ").replacing(#/ [KMGT]?(Byte|bit)/#, with: " $unit")
            line = line.replacing(#/\w{3}, N \w{3} N N:N:N \w+/#, with: "DATE").replacing(#/^(iperf|swerf) N\.N.*/#, with: "VERSION")
            // Each once: an interval more or less is a matter of moments.
            if !lines.contains(line) { lines.append(line) }
        }
        return lines
    }

    @Test(arguments: [
        "-t 1 -b 10M", "-t 1 -b 10M -R", "-t 1 -b 10M --bidir", "-t 1 -b 10M -P 2", "-t 1 -b 10M -V", "-u -t 1 -b 10M", "-u -t 1 -b 10M -R", "-u -t 1 -b 10M --bidir", "-u -t 1 -b 10M -P 2 -V",
        "-t 1 -b 10M -T title", "-t 1 -b 10M -f k", "-t 1 -b 10M -f M", "-t 1 -b 10M --get-server-output", "-t 1 -b 10M -O 1", "-t 1 -b 10M -i 0.5", "-t 1 -b 10M -i 0",
    ]) func `the same lines`(command: String) throws {
        let arguments = command.split(separator: " ").map(String.init), iperf3 = try #require(Programs.iperf3), swerf = try #require(Programs.swerf)
        let expected = try run(iperf3, iperf3, arguments, isJSON: false), own = try run(swerf, swerf, arguments, isJSON: false)
        #expect(Self.shape(own.client.output) == Self.shape(expected.client.output))
        #expect(Self.shape(own.server.output) == Self.shape(expected.server.output))
        #expect(own.client.errors == expected.client.errors && own.server.errors == expected.server.errors)
    }

    // MARK: Files

    /// (iperf3's server stops when it hears of the end, and drops what it hasn't read: swerf's client gives it time.)
    @Test(arguments: Pair.allCases, [1, 3_000_000]) func files(pair: Pair, count: Int) throws {
        let directory = try TemporaryDirectory(prefix: "swerf")
        defer { directory.remove() }
        let contents = Data(SampleBytes.random(count, seed: 9)), (client, server) = try pair.paths()
        try contents.write(to: directory.path("in"))
        let outcome = try run(client, server, ["-F", directory.path("in").path], serverArguments: ["-F", directory.path("out").path])
        #expect(outcome.client.exitCode == 0 && outcome.server.exitCode == 0)
        let received = try Data(contentsOf: directory.path("out"))
        // iperf3's client says it's over while its last bytes are on their way.
        if pair == .iperf3ToSwerf { #expect(contents.starts(with: received)) } else { #expect(received == contents) }
        #expect(outcome.json["end"]?["sum_sent"]?["bytes"]?.integer == Int64(count))
    }

    @Test func `a file's report`() throws {
        let directory = try TemporaryDirectory(prefix: "swerf"), swerf = try #require(Programs.swerf)
        defer { directory.remove() }
        try Data(count: 1_000_000).write(to: directory.path("in"))
        let outcome = try run(swerf, swerf, ["-F", directory.path("in").path], serverArguments: ["-F", directory.path("out").path], isJSON: false)
        #expect(outcome.client.output.contains("        Sent  977 KByte /  977 KByte (100%) of \(directory.path("in").path)\n"))
        #expect(outcome.server.output.contains("        Sent  977 KByte /  977 KByte (100%) of \(directory.path("out").path)\n"))
    }

    // MARK: Who may

    @Test(arguments: Pair.allCases, [false, true]) func authentication(pair: Pair, isOld: Bool) throws {
        let directory = try TemporaryDirectory(prefix: "swerf")
        defer { directory.remove() }
        for (name, text) in [("public", TestKeys.publicKey), ("private", TestKeys.privateKey), ("users", TestKeys.users)] { try text.write(to: directory.path(name), atomically: false, encoding: .utf8) }
        let (client, server) = try pair.paths(), old = isOld ? ["--use-pkcs1-padding"] : [], port = try #require(Socket.freePort())
        func listen() throws -> Program {
            let program = try Program(
                server, ["-s", "-1", "-p", "\(port)", "--forceflush", "--rsa-private-key-path", directory.path("private").path, "--authorized-users-path", directory.path("users").path] + old
            )
            try #require(program.wait(for: "Server listening"))
            return program
        }
        var listening = try listen()
        func connect(_ password: String, _ user: String = "mario") throws -> Program.Result {
            // (A client has no option for the older padding: iperf3's refuses it as the server's.)
            try Program.run(client, ["-c", "127.0.0.1", "-p", "\(port)", "-n", "1000", "--username", user, "--rsa-public-key-path", directory.path("public").path], environment: ["IPERF3_PASSWORD": password])
        }
        guard !isOld else {
            // So the two never understand each other, and say so.
            #expect(try connect("rossi").exitCode == 1)
            return
        }
        // iperf3's server hangs up, and is gone a moment later: its port is only free then.
        func listenAgain() throws {
            _ = listening.finish()
            listening = try listen()
        }
        for (password, user) in [("wrong", "mario"), ("rossi", "nobody")] {
            let result = try connect(password, user)
            #expect(result.exitCode == 1)
            if pair == .swerfToIperf3 { try listenAgain() } else { #expect(result.errors.contains("test authorization failed")) }
        }
        // Somebody without a name.
        #expect(try Program.run(client, ["-c", "127.0.0.1", "-p", "\(port)", "-n", "1"]).exitCode == 1)
        if pair == .swerfToIperf3 { try listenAgain() }
        #expect(try connect("rossi").exitCode == 0)
        #expect(listening.finish().exitCode == 0)
    }

    // MARK: Interrupted

    /// `^C` with somebody who reads: the whole report is there, as JSON too, which is written after the signal.
    @Test(arguments: [true, false]) func `interrupted, as JSON`(isClient: Bool) throws {
        let swerf = try #require(Programs.swerf), port = try #require(Socket.freePort()), told = ["-i", "0.1", "--forceflush"]
        let server = try Program(swerf, ["-s", "-p", "\(port)"] + (isClient ? told : ["-J"]))
        // (One that reports as JSON doesn't say when it listens: until then nobody's there.)
        if isClient { try #require(server.wait(for: "Server listening")) } else { while Socket.connected(SOCK_STREAM, to: UInt16(port)) == nil {} }
        let command = ["-c", "127.0.0.1", "-p", "\(port)", "-t", "60", "-b", "10M", "-P", "20"] + (isClient ? ["-J"] : told)
        var client = try Program(swerf, command)
        // The other one says when it's running. (A server may be busy still with whoever asked whether it's there.)
        while !(isClient ? server : client).wait(for: "bits/sec", count: 2) {
            try #require(!isClient && client.finish().errors.contains("busy"))
            client = try Program(swerf, command)
        }
        (isClient ? client : server).send(SIGINT)
        let result = (isClient ? client : server).finish()
        #expect(result.exitCode == 0)
        if isClient { server.send(SIGINT) }
        _ = (isClient ? server : client).finish()
        // (A server's first report is about whoever asked.)
        let text = result.output.range(of: "\n{\n", options: .backwards).map { String(result.output[$0.lowerBound...]) } ?? result.output
        let report = try JSONValue(json: Array(text.utf8).span.bytes)
        #expect(report["end"]?["streams"]?.array?.count == 20)
        #expect(report["error"]?.string?.hasSuffix("has terminated by signal Interrupt: 2(2)") == true)
    }

    /// `^C` at either end: both tell what there is, and why.
    @Test(arguments: Pair.allCases, [true, false]) func interrupted(pair: Pair, isClient: Bool) throws {
        let (clientPath, serverPath) = try pair.paths(), port = try #require(Socket.freePort())
        let server = try Program(serverPath, ["-s", "-1", "-p", "\(port)", "--forceflush"])
        try #require(server.wait(for: "Server listening"))
        let client = try Program(clientPath, ["-c", "127.0.0.1", "-p", "\(port)", "-t", "60", "-b", "10M", "-i", "0.2", "--forceflush"])
        // Two intervals: it's running.
        try #require(client.wait(for: "bits/sec", count: 2))
        (isClient ? client : server).send(SIGINT)
        let result = client.finish(), other = server.finish()
        #expect(result.exitCode >= 0 && other.exitCode >= 0)
        #expect(result.output.contains("sender") && other.output.contains("receiver"))
        #expect((isClient ? result : other).errors.contains(isClient ? "interrupt - the client has terminated by signal Interrupt: 2(2)" : "interrupt - the server has terminated by signal Interrupt: 2(2)"))
        #expect((isClient ? other : result).errors.contains(isClient ? "the client has terminated" : "the server has terminated"))
    }
}
