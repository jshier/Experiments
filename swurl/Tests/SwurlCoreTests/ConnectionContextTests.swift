import Bytes
import BytesCrypto
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// What one connection leaves for others, and to whom it's never to go: a server that gives tickets for early data to all.
@Suite struct ConnectionContextTests {
    private typealias Step = ScriptedQUICServer.Step

    private static func server(connectionCount: Int, otherCertificateByteCount: Int? = nil) throws -> QUICFront {
        var options = ScriptedQUICServer.Options()
        options.otherCertificateByteCount = otherCertificateByteCount
        options.takesDatagrams = true
        options.unidirectionalStreamCount = 100
        return try QUICFront(ScriptedQUICServer([[Step]](repeating: [WebTransportTests.settings, .giveTicket, .waitForRequest, WebTransportTests.accepts], count: connectionCount), options: options))
    }

    /// Whether another session's connection goes on with an earlier one's.
    private static func resumes(_ server: QUICFront, _ context: ConnectionContext, _ configure: (inout WebTransportClientOptions) -> Void = { _ in }) throws -> Bool {
        var options = WebTransportClientOptions()
        options.context = context
        options.transfer.tls.verifies = false
        configure(&options)
        return try WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/", options, until: .in(.seconds(20))).isResumed
    }

    /// One whose connections never try a second socket, which would have no session, because the machine is busy.
    private static func context(_ time: @escaping @Sendable () -> UInt64 = { 1 << 40 }) -> ConnectionContext {
        ConnectionContext(keepsSecrets: true, sessionTime: time, keptSocketPatience: .max)
    }

    @Test func defaults() {
        #expect(WebSocketClientOptions().context === ConnectionContext.shared && WebTransportClientOptions().context === ConnectionContext.shared)
        #expect(Client().context !== Client().context && Client().context !== ConnectionContext.shared)
        #expect(ConnectionContext().sessionCount == 0 && ConnectionContext().identityCount == 0)
    }

    /// Two contexts have nothing in common, and connections of one only what was found out by the same rules.
    @Test(.timeLimit(.minutes(1))) func webTransport() throws {
        let server = try Self.server(connectionCount: 10), context = Self.context(), other = Self.context()
        #expect(try !Self.resumes(server, context))
        #expect(context.sessionCount == 1 && other.sessionCount == 0)
        #expect(try !Self.resumes(server, other))
        #expect(try Self.resumes(server, context))
        // Each is used once.
        #expect(context.sessionCount == 1 && other.sessionCount == 1)
        // One that checks the certificate doesn't go on with one that nobody checked; and is refused.
        #expect(throws: (any Error).self) { try Self.resumes(server, context) { $0.transfer.tls.verifies = true } }
        #expect(context.sessionCount == 1)
        #expect(try !Self.resumes(server, context) { $0.transfer.tls.minimumVersion = .tls1_3 })
        #expect(try !Self.resumes(server, context) { $0.transfer.tls.keepsSessions = false })
        #expect(context.sessionCount == 2)
        context.removeAll()
        #expect(context.sessionCount == 0 && other.sessionCount == 1)
        #expect(try !Self.resumes(server, context))
    }

    private final class Clock: Sendable {
        private let nanoseconds = Atomic(UInt64(1) << 40)
        var time: UInt64 { nanoseconds.load(ordering: .relaxed) }
        func advance(seconds: UInt64) { nanoseconds.add(seconds * 1_000_000_000, ordering: .relaxed) }
    }

    /// The server says two hours. Whoever connects next, to whomever, clears those that are over.
    @Test(.timeLimit(.minutes(1))) func expiredSessions() throws {
        let servers = try [Self.server(connectionCount: 3), Self.server(connectionCount: 2)], clock = Clock()
        let context = Self.context { clock.time }
        #expect(try !Self.resumes(servers[0], context))
        clock.advance(seconds: 7_199)
        #expect(try Self.resumes(servers[0], context))
        clock.advance(seconds: 7_199)
        #expect(try !Self.resumes(servers[1], context))
        #expect(context.sessionCount == 2)
        clock.advance(seconds: 1)
        #expect(try Self.resumes(servers[1], context))
        #expect(context.sessionCount == 1)
        #expect(try !Self.resumes(servers[0], context))
    }

    /// A server's session has the certificates it showed with it, as long as they are: one with more than are remembered elsewhere isn't kept.
    @Test(.timeLimit(.minutes(1))) func longChains() throws {
        for (byteCount, isKept) in [(60_000, true), (66_000, false)] {
            let server = try Self.server(connectionCount: 2, otherCertificateByteCount: byteCount), context = Self.context()
            for index in 0..<2 { #expect(try Self.resumes(server, context) == (isKept && index > 0)) }
            #expect(context.sessionCount == (isKept ? 1 : 0))
        }
    }

    /// Servers that name themselves by tokens for addresses: a connection's is the next one's, but not after seven days, which a server could go on forever with.
    static func tokenServer(connectionCount: Int) throws -> QUICFront {
        var options = ScriptedQUICServer.Options()
        options.takesDatagrams = true
        options.unidirectionalStreamCount = 100
        // (NEW_TOKEN.)
        let scripts = (0..<connectionCount).map { [WebTransportTests.settings, .frames([0x07, 1, UInt8($0)]), .waitForRequest, WebTransportTests.accepts] }
        return try QUICFront(ScriptedQUICServer(scripts, options: options))
    }

    @Test(.timeLimit(.minutes(1))) func addressTokens() throws {
        let server = try Self.tokenServer(connectionCount: 5), clock = Clock()
        let context = Self.context { clock.time }
        #expect(try !Self.resumes(server, context))
        clock.advance(seconds: 604_799)
        #expect(try !Self.resumes(server, context))
        clock.advance(seconds: 604_800)
        #expect(try !Self.resumes(server, context) && !Self.resumes(server, context))
        context.removeAll()
        #expect(try !Self.resumes(server, context))
        #expect(server.stop().map { Set($0.initialTokens) } == [[[]], [[0]], [[]], [[2]], [[]]])
    }

    /// What asks for a session or a WebSocket isn't sent before the handshake is done, whatever the options say: it does more than ask.
    @Test(.timeLimit(.minutes(1))) func neverEarly() throws {
        let server = try Self.server(connectionCount: 4), context = Self.context()
        for index in 0..<2 { #expect(try Self.resumes(server, context) { $0.transfer.sendsEarlyData = true } == (index > 0)) }
        var options = WebSocketClientOptions()
        options.context = context
        options.transfer.tls.verifies = false
        options.transfer.sendsEarlyData = true
        options.offersHTTP3 = true
        for index in 0..<2 {
            let socket = try WebSocketClient("wss://127.0.0.1:\(server.port)/", options, until: .in(.seconds(20)))
            let isResumed = socket.isResumed
            #expect(isResumed, "\(index)")
        }
        let seen = server.stop()
        #expect(seen.count == 4 && seen.allSatisfy { $0.earlyPacketCount == 0 && !$0.request.isEmpty })
    }

    /// What's found out from files, by many threads and more sets of files than are kept: each by its own.
    @Test(.ownThreads(timeLimit: .minutes(1))) func manyRoots() async throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), names = ["valid", "self-signed-trusted"], host = Array("www.example.com".utf8)
        defer { directory.remove() }
        func file(_ name: String, _ kind: String) throws -> Data { try Data(contentsOf: TestData.file(set: "tls-certificates", name: "\(name).\(kind).pem")) }
        let chains = try names.map { try X509Certificate.decodePEM([UInt8](file($0, "chain")).span.bytes) }
        let sets = try (0..<24).map { index in
            let path = directory.url.appending(path: "\(index).pem")
            try file(names[index % 2], "store").write(to: path)
            var options = TLSOptions()
            options.rootFiles = [Array(path.path(percentEncoded: false).utf8)]
            return options
        }
        let trust = ConnectionContext().trust
        await withTaskGroup { group in
            for start in 0..<8 {
                group.addTask {
                    for round in 0..<100 {
                        let index = (start * 3 + round) % sets.count
                        #expect(Self.trusts(trust, chains[index % 2], host, sets[index]))
                        #expect(!Self.trusts(trust, chains[1 - index % 2], host, sets[index]))
                    }
                }
            }
        }
    }

    private static func trusts(_ trust: SharedTrust, _ chain: [[UInt8]], _ host: [UInt8], _ options: TLSOptions) -> Bool {
        // (2027-01-01.)
        do { try trust.verify(chain, status: nil, host: host, options, unixTime: 1_798_761_600) } catch { return false }
        return true
    }

    /// For which each time it's asked is a second after the last.
    private static func trustAfterSeconds() -> SharedTrust {
        let time = Mutex<UInt64>(0)
        return SharedTrust { time.withLock { time in
            time += 1_000_000_000
            return time
        } }
    }

    /// Whether a file was replaced is asked once a second.
    @Test func rootsWithinASecond() throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), host = Array("www.example.com".utf8), time = Mutex<UInt64>(1 << 40), trust = SharedTrust { time.withLock { $0 } }
        defer { directory.remove() }
        func contents(_ name: String, _ kind: String) throws -> Data { try Data(contentsOf: TestData.file(set: "tls-certificates", name: "\(name).\(kind).pem")) }
        let chain = try X509Certificate.decodePEM([UInt8](contents("valid", "chain")).span.bytes), file = directory.url.appending(path: "roots.pem")
        let right = try contents("valid", "store"), wrong = try contents("self-signed-trusted", "store")
        var options = TLSOptions()
        options.rootFiles = [Array(file.path(percentEncoded: false).utf8)]
        func trusts() -> Bool { Self.trusts(trust, chain, host, options) }
        try right.write(to: file)
        #expect(trusts())
        time.withLock { $0 += 999_999_999 }
        try wrong.write(to: file)
        #expect(trusts())
        time.withLock { $0 += 1 }
        #expect(!trusts())
        // From then on: the next second begins when it was asked, or read.
        time.withLock { $0 += 999_999_999 }
        try right.write(to: file)
        #expect(!trusts())
        time.withLock { $0 += 1 }
        #expect(trusts())
        time.withLock { $0 += 1_000_000_000 }
        #expect(trusts())
        time.withLock { $0 += 999_999_999 }
        try wrong.write(to: file)
        #expect(trusts())
    }

    /// Roots are read again when their file is another, or says something else; and a folder's when one comes or goes, or is written to.
    @Test func rootsReplaced() throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), host = Array("www.example.com".utf8), trust = Self.trustAfterSeconds()
        defer { directory.remove() }
        func contents(_ name: String, _ kind: String) throws -> Data { try Data(contentsOf: TestData.file(set: "tls-certificates", name: "\(name).\(kind).pem")) }
        let chain = try X509Certificate.decodePEM([UInt8](contents("valid", "chain")).span.bytes)
        let right = try contents("valid", "store"), wrong = try contents("self-signed-trusted", "store")
        func trusts(_ options: TLSOptions) -> Bool { Self.trusts(trust, chain, host, options) }
        func judges(_ options: TLSOptions) -> Bool { (try? trust.judge(for: options)) != nil }

        let file = directory.url.appending(path: "roots.pem")
        var options = TLSOptions()
        options.rootFiles = [Array(file.path(percentEncoded: false).utf8)]
        try right.write(to: file)
        #expect(trusts(options) && trusts(options))
        try wrong.write(to: file, options: .atomic)
        #expect(!trusts(options) && !trusts(options))
        // (The same file.)
        try right.write(to: file)
        #expect(trusts(options))
        try FileManager.default.removeItem(at: file)
        #expect(!trusts(options))
        try right.write(to: file)
        #expect(judges(options))

        let folder = directory.url.appending(path: "folder"), first = folder.appending(path: "00000000.0"), second = folder.appending(path: "00000000.1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        options = TLSOptions()
        options.rootDirectories = [Array(folder.path(percentEncoded: false).utf8)]
        #expect(!trusts(options))
        try wrong.write(to: first)
        #expect(!trusts(options))
        try right.write(to: second)
        #expect(trusts(options) && trusts(options))
        try FileManager.default.removeItem(at: second)
        #expect(!trusts(options))
        try right.write(to: first)
        #expect(trusts(options))
        // What was written over in place is another, though its size and time say otherwise; and what may not be read any more isn't there.
        options.rootFiles = [Array(file.path(percentEncoded: false).utf8)]
        options.rootDirectories = []
        let size = max(right.count, wrong.count)
        func padded(_ data: Data) -> Data { data + Data(repeating: 10, count: size - data.count) }
        try padded(right).write(to: file)
        #expect(trusts(options))
        var status = stat()
        #expect(stat(file.path, &status) == 0)
        try padded(wrong).write(to: file)
        let times = [status.st_atimespec, status.st_mtimespec]
        #expect(utimensat(AT_FDCWD, file.path, times, 0) == 0)
        #expect(!trusts(options))
        try padded(right).write(to: file)
        #expect(trusts(options))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(!trusts(options))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // What's no good is read again, too.
        options = TLSOptions()
        try Data().write(to: file)
        options.rootFiles = [Array(file.path(percentEncoded: false).utf8)]
        #expect(!judges(options))
        try right.write(to: file)
        #expect(judges(options))
    }

    /// A pipe can be read once, so what it said counts for as long as it's there; not once it's gone, or another has its name.
    @Test(.timeLimit(.minutes(1))) func rootsFromPipes() throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), host = Array("www.example.com".utf8), trust = Self.trustAfterSeconds()
        defer { directory.remove() }
        func contents(_ name: String, _ kind: String) throws -> Data { try Data(contentsOf: TestData.file(set: "tls-certificates", name: "\(name).\(kind).pem")) }
        let chain = try X509Certificate.decodePEM([UInt8](contents("valid", "chain")).span.bytes), named = directory.url.appending(path: "pipe").path
        func trusts(_ path: String) -> Bool {
            var options = TLSOptions()
            options.rootFiles = [Array(path.utf8)]
            return Self.trusts(trust, chain, host, options)
        }
        /// (Whoever opens a pipe to write to it waits for its reader.)
        func feed(_ data: Data) {
            #expect(mkfifo(named, 0o600) == 0)
            Thread.detachNewThread {
                let end = FileHandle(forWritingAtPath: named)
                try? end?.write(contentsOf: data)
                try? end?.close()
            }
        }
        try feed(contents("valid", "store"))
        #expect(trusts(named) && trusts(named))
        try FileManager.default.removeItem(atPath: named)
        #expect(!trusts(named))
        try feed(contents("valid", "store"))
        #expect(trusts(named))
        try FileManager.default.removeItem(atPath: named)
        try feed(contents("self-signed-trusted", "store"))
        #expect(!trusts(named))

        // As a shell gives them: `--cacert <(…)`.
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: contents("valid", "store"))
        try pipe.fileHandleForWriting.close()
        let path = "/dev/fd/\(pipe.fileHandleForReading.fileDescriptor)"
        #expect(trusts(path) && trusts(path))
    }
}

private func port(_ name: String) -> UInt16? { ProcessInfo.processInfo.environment[name].flatMap(UInt16.init) }

/// Client certificates, with an nginx that says who came (Tests/Servers/revocation, whose certificates they are), and WebSockets over TCP, with a Caddy. (That one takes no sessions where it asks for certificates.)
@Suite(.enabled(if: port("SWURL_HTTP2_WEBSOCKET_PORT") != nil && JudgedServers.folder != nil, "Caddy or nginx isn't running (mise run test starts them)")) struct SecureContextTests {
    /// Who the server says it's asked by, and whether it was on a connection that went on with an earlier one's session.
    private static func ask(_ client: inout Client, as certificate: ClientCertificate?, http3: Bool = false) throws -> (who: String, isResumed: Bool) {
        client.closeIdleConnections()
        let response = try Firewalk.fetch("/", at: JudgedServers.port, on: "client.localhost", using: &client) { options in
            options.tls.verifies = false
            options.tls.clientCertificate = certificate
            if http3 { options.http3 = .only }
        }
        #expect(response.status == 200)
        return (String(decoding: response.body, as: UTF8.self), response.info.resumedSessionCount == 1)
    }

    private static func certificate(_ name: String) -> ClientCertificate {
        func path(_ file: String) -> [UInt8] { Array(JudgedServers.folder!.appending(path: file).path(percentEncoded: false).utf8) }
        var certificate = ClientCertificate(file: path("\(name).pem"))
        certificate.keyFile = path("\(name).key")
        return certificate
    }

    /// A session got with one certificate is never another's, nor anyone's who shows none; and the process's context has neither it nor the key.
    @Test(arguments: [false, true]) func clientCertificates(http3: Bool) throws {
        let context = ConnectionContext()
        var client = Client(context: context), second = Client(context: context)
        for index in 0..<2 {
            for name in ["good", "revoked", nil] {
                // (What one client left, another goes on with.)
                let answer = try index == 0 ? Self.ask(&client, as: name.map(Self.certificate), http3: http3) : Self.ask(&second, as: name.map(Self.certificate), http3: http3)
                #expect(answer.isResumed == (index > 0))
                #expect(name.map { answer.who.contains("CN=\($0) ") } ?? !answer.who.contains("CN="))
            }
        }
        #expect(context.identityCount == 2)
        // Another password, or another way to read it, is another too.
        var other = Self.certificate("good")
        other.password = SecretBytes(copying: "secret".utf8Span.span.bytes)
        #expect(try !Self.ask(&second, as: other, http3: http3).isResumed)

        let secretive = ConnectionContext(keepsSecrets: false)
        client = Client(context: secretive)
        for _ in 0..<2 {
            let answer = try Self.ask(&client, as: Self.certificate("good"), http3: http3)
            #expect(!answer.isResumed && answer.who.contains("CN=good "))
        }
        #expect(secretive.identityCount == 0 && secretive.sessionCount == 0)
        for index in 0..<2 { #expect(try Self.ask(&client, as: nil, http3: http3).isResumed == (index > 0)) }
        #expect(secretive.sessionCount > 0)
    }

    /// A certificate and key that were replaced are read again, and the old one's sessions are nobody's: with them the server would take the client for who it was.
    @Test(arguments: [false, true]) func clientCertificateReplaced(http3: Bool) throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), file = directory.url.appending(path: "client.pem"), key = directory.url.appending(path: "client.key")
        defer { directory.remove() }
        func replace(by name: String) throws {
            for (path, kind) in [(file, "pem"), (key, "key")] { try Data(contentsOf: JudgedServers.folder!.appending(path: "\(name).\(kind)")).write(to: path, options: .atomic) }
        }
        var certificate = ClientCertificate(file: Array(file.path(percentEncoded: false).utf8))
        certificate.keyFile = Array(key.path(percentEncoded: false).utf8)
        var client = Client()
        for name in ["good", "revoked"] {
            try replace(by: name)
            for index in 0..<2 {
                let answer = try Self.ask(&client, as: certificate, http3: http3)
                #expect(answer.who.contains("CN=\(name) ") && answer.isResumed == (index > 0))
            }
        }
        #expect(client.context.identityCount == 1)
    }

    /// Nor is what a server knows the client's address by.
    @Test(.timeLimit(.minutes(1))) func addressTokenOfReplacedCertificate() throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), file = directory.url.appending(path: "client.pem"), server = try ConnectionContextTests.tokenServer(connectionCount: 4)
        defer { directory.remove() }
        var options = WebTransportClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        options.transfer.tls.clientCertificate = ClientCertificate(file: Array(file.path(percentEncoded: false).utf8))
        for name in ["good", "revoked"] {
            let parts = try ["pem", "key"].map { try Data(contentsOf: JudgedServers.folder!.appending(path: "\(name).\($0)")) }
            try (parts[0] + parts[1]).write(to: file, options: .atomic)
            for _ in 0..<2 { _ = try WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/", options, until: .in(.seconds(20))) }
        }
        #expect(server.stop().map { Set($0.initialTokens) } == [[[]], [[0]], [[]], [[2]]])
    }

    /// The second connection for WebSockets is made with the first's session, once that received something.
    @Test(arguments: [false, true]) func webSockets(offersHTTP2: Bool) throws {
        var options = WebSocketClientOptions()
        options.transfer.tls.verifies = false
        options.offersHTTP2 = offersHTTP2
        options.context = ConnectionContext()
        let url = try "wss://127.0.0.1:\(#require(port("SWURL_HTTP2_WEBSOCKET_PORT")))/websocket/echo"
        for index in 0..<3 {
            var socket = try WebSocketClient(url, options, until: .in(.seconds(20)))
            let isResumed = socket.isResumed
            #expect(isResumed == (index > 0))
            try socket.send("a")
            _ = try socket.receive(until: .in(.seconds(20))) { _ in }
            #expect(options.context.sessionCount > 0)
        }
        options.context = ConnectionContext()
        #expect(try !WebSocketClient(url, options, until: .in(.seconds(20))).isResumed)
    }
}
