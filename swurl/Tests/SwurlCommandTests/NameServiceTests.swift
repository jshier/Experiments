import BytesSockets
import BytesTesting
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// `--doh-url` with a SOCKS proxy that's given addresses: the DNS server is asked for them, as for all others, and the system never hears the name. (The server says 127.0.0.1, whatever it's asked.)
@Suite(.enabled(if: SecureParity.isRunningProxy && ParityPrograms.curl != nil, "the https proxy isn't running (mise run test starts it), or brew's curl isn't there"))
struct NameServiceTests {
    /// What a program said, and what it asked the proxy for, in hexadecimal digits.
    private static func run(_ program: String?, _ option: String) throws -> (exitCode: Int32, output: String, asked: [String]) {
        let isVersion4 = option.contains("socks4"), server = try ScriptedServer()
        let granted: [UInt8] = isVersion4 ? [0, 90, 0, 81, 127, 0, 0, 1] : [5, 0, 0, 1, 127, 0, 0, 1, 0, 81]
        server.start([(isVersion4 ? [.read(9)] : [.readGreeting, .send([5, 0]), .read(10)]) + [.send(granted), .readRequest, .send(http())]])
        let line = "-q -sS -m 10 --doh-url https://127.0.0.1:\(SecureParity.proxyPort)/dns --doh-insecure \(option)127.0.0.1:\(server.port) http://nobody.example:81/"
        let result = try Program.run(#require(program), line.split(separator: " ").map(String.init), isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(20))
        #expect(result.errors.isEmpty)
        return (result.exitCode, result.output, server.stop().map { String(decoding: $0, as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? "" })
    }

    @Test(arguments: ["--socks5 ", "--socks4 ", "-4 --socks5 ", "-x socks5://"]) func socks(_ option: String) throws {
        let (curl, swurl) = try (Self.run(ParityPrograms.curl, option), Self.run(ParityPrograms.swurl, option))
        #expect(swurl.exitCode == 0 && swurl.output == "ok\n" && swurl == curl)
    }
}

private enum NameServer {
    static let port = ProcessInfo.processInfo.environment["SWURL_NAME_SERVICE_PORT"].flatMap(UInt16.init) ?? 0
}

/// What a server for names says, and doesn't (`Tests/Servers/names`), to both programs: what each makes of it, and how often it asks.
@Suite(.enabled(if: NameServer.port != 0 && ParityPrograms.curl != nil, "no server for names is running (mise run test starts it), or brew's curl isn't there"))
struct NameServiceAnswerTests {
    struct Case: Sendable, CustomTestStringConvertible {
        /// What the name starts with, which says what the server does.
        var kind: String
        var options = ""
        /// How many requests there are, one after the other.
        var count = 1
        /// Whether the server speaks HTTP/1.1 only.
        var isOld = false
        var testDescription: String { "\(kind) \(options) \(count)\(isOld ? ", HTTP/1.1" : "")" }
    }

    private struct Outcome: Equatable {
        var exitCode: Int32, output: String, messages: String
        /// The questions' types, and on how many connections they came.
        var asked: [String], connectionCount: Int
    }

    private static func run(_ program: String?, _ test: Case) throws -> Outcome {
        let server = try ScriptedServer(), name = "\(test.kind)-\(UInt32.random(in: 0 ... .max)).test", service = "https://127.0.0.1:\(NameServer.port + (test.isOld ? 1 : 0))"
        defer { _ = server.stop() }
        server.start(Array(repeating: answer(http(), http()), count: 3))
        let line = "-q -sS -m 10 --doh-url \(service)/q --doh-insecure \(test.options)" + String(repeating: " http://\(name):\(server.port)/", count: test.count)
        func run(_ program: String?, _ line: String) throws -> Program.Result {
            try Program.run(#require(program), line.split(separator: " ").map(String.init), isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(20))
        }
        let result = try run(program, line), questions = try run(ParityPrograms.curl, "-q -sSk \(service)/\(name)").output.split(separator: "\n").map { $0.split(separator: " ") }
        let messages = result.errors.replacing(name, with: "NAME").replacing(#/\d+ milliseconds/#, with: "N milliseconds").replacing("swurl", with: "curl")
        return Outcome(exitCode: result.exitCode, output: result.output, messages: messages, asked: questions.map { String($0[0]) }.sorted(), connectionCount: Set(questions.map { $0[1] }).count)
    }

    @Test(arguments: [
        // (Answered only once both kinds have been asked for.)
        Case(kind: "both"), Case(kind: "both", count: 2),
        Case(kind: "good"), Case(kind: "good", options: "-4"), Case(kind: "good", options: "-6"), Case(kind: "nodata", options: "-4"), Case(kind: "good", options: "-H Connection:close", count: 3),
        // What's no answer fails the request that asked, unless the other kind has one, and isn't kept.
        Case(kind: "once503", count: 2), Case(kind: "always503", count: 2), Case(kind: "oncefail", count: 2), Case(kind: "servfail"), Case(kind: "garbage"),
        Case(kind: "six503"), Case(kind: "four503"), Case(kind: "once503", options: "-4", count: 2),
        // What's one is, that there's no address too.
        Case(kind: "nx", count: 2), Case(kind: "nodata", count: 2), Case(kind: "hang", options: "-m 0.2"),
        // One that says nothing of a kind isn't waited for.
        Case(kind: "only4", options: "-m 5"), Case(kind: "only4", options: "--connect-timeout 5"),
    ])
    func answers(_ test: Case) throws {
        let (curl, swurl) = try (Self.run(ParityPrograms.curl, test), Self.run(ParityPrograms.swurl, test))
        #expect(swurl == curl)
        #expect(!swurl.asked.isEmpty)
    }

    /// Over HTTP/1.1 curl asks for one kind after the other, on one connection.
    @Test func atOnceByHTTP1() throws {
        #expect(try Self.run(ParityPrograms.swurl, Case(kind: "both", isOld: true)) == Outcome(exitCode: 0, output: "ok\n", messages: "", asked: ["1", "28"], connectionCount: 2))
    }
}

/// One service for all threads that make a client's connections.
@Suite(.enabled(if: NameServer.port != 0 && ParityPrograms.curl != nil, "no server for names is running (mise run test starts it), or brew's curl isn't there"))
struct SharedNameServiceTests {
    private static let options = TransferOptions()
    /// A name that nobody has asked for.
    private static func name(_ kind: String) -> String { "\(kind)-\(UInt64.random(in: 0 ... .max)).test" }

    private static func service(_ port: UInt16 = NameServer.port) throws -> NameServiceOptions {
        var options = try NameServiceOptions(url: HTTPURL("https://127.0.0.1:\(port)/q"))
        options.verifies = false
        return options
    }

    private static func ask(
        _ names: SecureNameService, _ name: String, _ family: ConnectionOptions.Family = .v4, until deadline: Deadline = .in(.seconds(20)), abort: HandshakeAbort? = nil
    ) throws -> Int { try names.addresses(of: Array(name.utf8), port: 80, family, service(), options, deadline: deadline, abort: abort).count }

    /// What the server was asked about some names: the questions' types, and on which connections.
    private static func asked(_ names: [String]) throws -> (types: [String], connections: Set<String>) {
        let lines = try names.flatMap { name in
            try Program.run(#require(ParityPrograms.curl), ["-q", "-sSk", "https://127.0.0.1:\(NameServer.port)/\(name)"]).output.split(separator: "\n").map { $0.split(separator: " ") }
        }
        return (lines.map { String($0[0]) }, Set(lines.map { String($0[1]) }))
    }

    /// Ten names, and one of them by six: side by side, one connection, and each question once.
    @Test func manyAtOnce() throws {
        let names = SecureNameService(ConnectionContext()), all = (0..<10).map { _ in Self.name("good") }, counts = Mutex<[Int]>([])
        defer { names.close() }
        DispatchQueue.concurrentPerform(iterations: 15) { index in
            let count = (try? Self.ask(names, all[max(index - 5, 0)], .any)) ?? 0
            counts.withLock { $0.append(count) }
        }
        #expect(counts.withLock { $0 } == Array(repeating: 1, count: 15))
        let (types, connections) = try Self.asked(all)
        #expect(types.sorted() == Array(repeating: "1", count: 10) + Array(repeating: "28", count: 10))
        #expect(connections.count == 1)
    }

    /// The command's transfers side by side have their connections made by many threads.
    @Test func parallelTransfers() throws {
        let server = try ScriptedServer(), all = (0..<8).map { _ in Self.name("good") }
        defer { _ = server.stop() }
        server.start(Array(repeating: answer(http()), count: 8))
        let line = ["-q", "-sS", "-Z", "-m", "10", "--doh-url", "https://127.0.0.1:\(NameServer.port)/q", "--doh-insecure"] + all.map { "http://\($0):\(server.port)/" }
        let result = try Program.run(#require(ParityPrograms.swurl), line, isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(20))
        #expect(result.exitCode == 0 && result.errors.isEmpty)
        let (types, connections) = try Self.asked(all)
        #expect(types.count == 16)
        #expect(connections.count == 1)
    }

    /// Two who ask different servers, or judge them differently, never have each other's answers.
    @Test func othersServices() throws {
        let names = SecureNameService(ConnectionContext()), name = Self.name("good")
        defer { names.close() }
        #expect(try Self.ask(names, name) == 1)
        var service = try Self.service()
        service.verifies = true
        // (Its certificate is nobody's that's trusted.)
        #expect(throws: (any Error).self) { try names.addresses(of: Array(name.utf8), port: 80, .v4, service, Self.options, deadline: .in(.seconds(20)), abort: nil) }
    }

    /// A kept connection that the server closes, or that it has forgotten, costs nobody the next name.
    @Test(arguments: ["last", "mute"]) func dyingConnections(_ kind: String) throws {
        let first = Mutex<Int32?>(nil)
        var silence = SecureNameService.silence
        silence.shortestInterval = 1_000_000
        silence.longestDoubt = 5_000_000
        // (Its system still acknowledges what comes: the network would have to go.)
        silence.pathLookup = { descriptor in
            first.withLock { first in
                first = first ?? descriptor
                return first == descriptor ? .unanswered(count: 2, roundTrip: 0) : .acknowledged
            }
        }
        let names = SecureNameService(ConnectionContext(), silence: kind == "mute" ? silence : SecureNameService.silence), before = Self.name(kind), after = Self.name("good")
        defer { names.close() }
        #expect(try Self.ask(names, before) == 1)
        #expect(try Self.ask(names, after) == 1)
        #expect(try Self.asked([before, after]).connections.count == 2)
    }

    /// A question that got stuck is asked again while somebody waits: those who come later would wait along for nothing.
    @Test func stuckQuestion() throws {
        let names = SecureNameService(ConnectionContext(), firstLimit: 50_000_000)
        defer { names.close() }
        #expect(try Self.ask(names, Self.name("oncehang")) == 1)
    }

    /// Closed while its connection is made: the socket goes with it, though its server says nothing.
    @Test(.timeLimit(.minutes(1))) func closedWhileConnecting() throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), names = SecureNameService(ConnectionContext())
        defer { gates.openAll() }
        // (The first of TLS, and nothing for it.)
        server.start([[.read(1), .open(1), .readHead, .open(2)]])
        var service = try NameServiceOptions(url: HTTPURL("https://127.0.0.1:\(server.port)/q"))
        service.verifies = false
        Thread.detachNewThread { [service] in _ = try? names.addresses(of: Array("a.test".utf8), port: 80, .v4, service, Self.options, deadline: .in(.seconds(40)), abort: nil) }
        gates.wait(1)
        names.close()
        gates.wait(2)
    }

    /// Whoever doesn't wait any more leaves the others waiting: one whose time is over, and one that's cancelled.
    @Test(.timeLimit(.minutes(1))) func leaving() {
        let names = SecureNameService(ConnectionContext()), name = Self.name("hang"), abort = HandshakeAbort()
        defer { names.close() }
        #expect(throws: Resolver.Failure.timedOut) { try Self.ask(names, name, until: Deadline(time: 1)) }
        let ends = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        Thread.detachNewThread {
            _ = try? Self.ask(names, name, abort: abort)
            ends.0.signal()
        }
        Thread.detachNewThread {
            _ = try? Self.ask(names, name)
            ends.1.signal()
        }
        while names.askerCount < 2 { usleep(100) }
        abort.abort()
        ends.0.wait()
        #expect(names.askerCount == 1)
        // The end of all.
        names.close()
        ends.1.wait()
        #expect(throws: Resolver.Failure.notFound) { try Self.ask(names, Self.name("good")) }
        while names.isAsking { usleep(100) }
    }
}
