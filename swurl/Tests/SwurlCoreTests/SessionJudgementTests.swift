import Bytes
import BytesCrypto
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// Tests/Servers/revocation, which `mise run test` starts; it makes the lists.
enum JudgedServers {
    static let port = ProcessInfo.processInfo.environment["SWURL_REVOCATION_PORT"].flatMap(UInt16.init)
    static let folder = ProcessInfo.processInfo.environment["SWURL_REVOCATION_DIRECTORY"].map { URL(filePath: $0, directoryHint: .isDirectory) }
}

/// A resumed connection is asked nothing about its certificate, so its session's are judged before that, by the roots and lists there are then. Against the servers of
/// Tests/Servers/revocation, whose certificates are good for seven days (`mise run test` starts them).
@Suite(.enabled(if: JudgedServers.port != nil && JudgedServers.folder != nil, "nginx with revoked certificates isn't running (mise run test starts it)"))
struct SessionJudgementTests {
    enum Way: CaseIterable {
        case tls1_2, tls1_3, quic

        func choose(_ options: inout TransferOptions) {
            switch self {
            case .tls1_2: options.tls.maximumVersion = .tls1_2
            case .tls1_3: options.tls.minimumVersion = .tls1_3
            case .quic: options.http3 = .only
            }
        }
    }

    /// Whether another connection, made after the last one is closed, goes on with a session.
    private func resumes(_ client: inout Client, _ name: String, _ way: Way, _ configure: (inout TransferOptions) -> Void = { _ in }) throws -> Bool {
        client.closeIdleConnections()
        let host = name == "good" ? "127.0.0.1" : "\(name).localhost"
        let response = try Firewalk.fetch("/", at: JudgedServers.port!, on: host, using: &client) { options in
            options.tls.rootFiles = [Array(JudgedServers.folder!.appending(path: "root.pem").path.utf8)]
            way.choose(&options)
            configure(&options)
        }
        #expect(response.status == 200 && response.info.connectionCount == 1)
        return response.info.resumedSessionCount == 1
    }

    /// One for which each look at its clock is a second after the last: roots and lists are asked about once a second.
    private static func context(unixTime: @escaping @Sendable () -> Int = { Int(Timestamp.now.seconds) }) -> ConnectionContext {
        let time = Mutex<UInt64>(1 << 40)
        return ConnectionContext(keepsSecrets: true, unixTime: unixTime, sessionTime: { time.withLock { time in
            time += 1_000_000_000
            return time
        } })
    }

    /// The list comes to name the server's certificate between two connections of one client.
    @Test(arguments: Way.allCases) func listReplaced(_ way: Way) throws {
        let directory = try TemporaryDirectory(), list = directory.url.appending(path: "lists.crl")
        defer { directory.remove() }
        func replaceList(by name: String) throws { try Data(contentsOf: JudgedServers.folder!.appending(path: name)).write(to: list, options: .atomic) }
        var client = Client(context: Self.context())
        let configure = { (options: inout TransferOptions) in options.tls.revocationFile = Array(list.path.utf8) }
        try replaceList(by: "before.crl")
        for index in 0..<2 { #expect(try resumes(&client, "revoked", way, configure) == (index > 0)) }
        try leaveSession(&client, "revoked", way, configure)
        try replaceList(by: "all.crl")
        let error = #expect(throws: TransferError.self) { _ = try resumes(&client, "revoked", way, configure) }
        #expect(error?.code == .peerVerificationFailed && error?.message.contains("revoked") == true)
        // And back again.
        try replaceList(by: "before.crl")
        #expect(try !resumes(&client, "revoked", way, configure))
        // One that can't be read says nothing: nobody goes on then.
        try leaveSession(&client, "revoked", way, configure)
        try replaceList(by: "damaged.crl")
        #expect(throws: TransferError.self) { _ = try resumes(&client, "revoked", way, configure) }
    }

    /// Has a session waiting. (With TLS 1.2 one that was gone on with may have left no new ticket.)
    private func leaveSession(_ client: inout Client, _ name: String, _ way: Way, _ configure: (inout TransferOptions) -> Void = { _ in }) throws {
        for _ in 0..<2 where client.context.sessionCount == 0 { _ = try resumes(&client, name, way, configure) }
        #expect(client.context.sessionCount > 0)
    }

    /// The list comes to name it, and the next request would go with the handshake: not to a server that isn't to be trusted any more.
    @Test(arguments: [Way.tls1_3, .quic]) func `early data`(_ way: Way) throws {
        let directory = try TemporaryDirectory(), list = directory.url.appending(path: "lists.crl")
        defer { directory.remove() }
        func replaceList(by name: String) throws { try Data(contentsOf: JudgedServers.folder!.appending(path: name)).write(to: list, options: .atomic) }
        // (The server looks at how old a session says it is: a clock that only jumps once.)
        let ahead = Mutex<UInt64>(0)
        var client = Client(context: ConnectionContext(keepsSecrets: true, sessionTime: { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + ahead.withLock { $0 } }))
        func fetch() throws -> TransferInfo {
            client.closeIdleConnections()
            return try Firewalk.fetch("/", at: JudgedServers.port!, on: "revoked.localhost", using: &client) { options in
                options.tls.rootFiles = [Array(JudgedServers.folder!.appending(path: "root.pem").path.utf8)]
                options.tls.revocationFile = Array(list.path.utf8)
                options.sendsEarlyData = true
                way.choose(&options)
            }.info
        }
        try replaceList(by: "before.crl")
        #expect(try fetch().earlyDataByteCount == 0)
        #expect(try fetch().earlyDataByteCount > 0)
        ahead.withLock { $0 = 1_000_000_000 }
        try replaceList(by: "all.crl")
        let error = #expect(throws: TransferError.self) { _ = try fetch() }
        #expect(error?.code == .peerVerificationFailed && error?.message.contains("revoked") == true)
        #expect(client.context.sessionCount == 0)
    }

    /// The roots come not to have the server's.
    @Test(arguments: Way.allCases) func rootsReplaced(_ way: Way) throws {
        let directory = try TemporaryDirectory(), roots = directory.url.appending(path: "roots.pem")
        defer { directory.remove() }
        func replaceRoots(by name: String) throws { try Data(contentsOf: JudgedServers.folder!.appending(path: name)).write(to: roots, options: .atomic) }
        var client = Client(context: Self.context())
        let configure = { (options: inout TransferOptions) in options.tls.rootFiles = [Array(roots.path.utf8)] }
        try replaceRoots(by: "root.pem")
        for index in 0..<2 { #expect(try resumes(&client, "good", way, configure) == (index > 0)) }
        try leaveSession(&client, "good", way, configure)
        try replaceRoots(by: "self.pem")
        let error = #expect(throws: TransferError.self) { _ = try resumes(&client, "good", way, configure) }
        #expect(error?.code == .peerVerificationFailed)
        try replaceRoots(by: "root.pem")
        #expect(try !resumes(&client, "good", way, configure))
    }

    /// A pin may be a file, and what it says is looked at each time, whatever else is asked of the certificate: a session, or a request before the handshake, doesn't
    /// go to a server whose key isn't the one there now; nor when there's none to see.
    @Test(arguments: Way.allCases, [false, true]) func pinReplaced(_ way: Way, verifies: Bool) throws {
        let directory = try TemporaryDirectory(), pin = directory.url.appending(path: "pin.der")
        defer { directory.remove() }
        let certificate = try X509Certificate.decodePEM([UInt8](Data(contentsOf: JudgedServers.folder!.appending(path: "good.pem"))).span.bytes)[0]
        let key = try Data([UInt8](copying: X509Certificate(derEncoded: certificate.span.bytes).subjectPublicKeyInfo))
        for sendsEarlyData in way == .tls1_2 ? [false] : [false, true] {
            var client = Client()
            func fetch() throws -> TransferInfo {
                client.closeIdleConnections()
                return try Firewalk.fetch("/", at: JudgedServers.port!, on: "good.localhost", using: &client) { options in
                    options.tls.rootFiles = [Array(JudgedServers.folder!.appending(path: "root.pem").path.utf8)]
                    options.tls.verifies = verifies
                    options.tls.pinnedKey = Array(pin.path.utf8)
                    options.sendsEarlyData = sendsEarlyData
                    way.choose(&options)
                }.info
            }
            for other in [Data("another key".utf8), nil] {
                try key.write(to: pin, options: .atomic)
                #expect(try fetch().resumedSessionCount == 0)
                let info = try fetch()
                #expect(info.resumedSessionCount == 1 && (info.earlyDataByteCount > 0) == sendsEarlyData)
                // (With TLS 1.2 one that was gone on with may have left no new ticket.)
                if client.context.sessionCount == 0 { _ = try fetch() }
                #expect(client.context.sessionCount > 0)
                if let other { try other.write(to: pin, options: .atomic) } else { try FileManager.default.removeItem(at: pin) }
                let error = #expect(throws: TransferError.self) { _ = try fetch() }
                #expect(error?.code == .pinnedKeyMismatch)
                #expect(client.context.sessionCount == 0)
            }
        }
    }

    /// A route's sessions were mostly given with the same certificates: once those are refused, nobody (macOS, perhaps) is asked about them again for each.
    @Test(arguments: [Way.tls1_3, .quic]) func `one judgement`(_ way: Way) throws {
        let directory = try TemporaryDirectory(), roots = directory.url.appending(path: "roots.pem")
        defer { directory.remove() }
        func replaceRoots(by name: String) throws { try Data(contentsOf: JudgedServers.folder!.appending(path: name)).write(to: roots, options: .atomic) }
        let calendar = Calendar()
        var client = Client(context: Self.context {
            calendar.countQuestion()
            return calendar.time
        })
        try replaceRoots(by: "root.pem")
        let configure = { (options: inout TransferOptions) in options.tls.rootFiles = [Array(roots.path.utf8)] }
        #expect(try !resumes(&client, "good", way, configure))
        #expect(client.context.sessionCount > 1 && calendar.questionCount == 0)
        try replaceRoots(by: "self.pem")
        #expect(throws: TransferError.self) { _ = try resumes(&client, "good", way, configure) }
        #expect(client.context.sessionCount == 0 && calendar.questionCount == 1)
    }

    /// Clients that share a context have its sessions, on helpers' threads too, and count their connections for themselves.
    @Test func clients() throws {
        let context = ConnectionContext()
        var first = Client(context: context), second = Client(context: context), other = Client()
        #expect(try !resumes(&first, "good", .tls1_3))
        #expect(try resumes(&second, "good", .tls1_3))
        #expect(try !resumes(&other, "good", .tls1_3))
        let info = try [first, first, second].map { client in
            var client = client
            client.closeIdleConnections()
            return try Firewalk.fetch("/", at: JudgedServers.port!, on: "good.localhost", using: &client) { $0.tls.verifies = false }.info
        }
        #expect(info.map(\.connectionNumber) == [1, 2, 1])
    }

    /// The server that looks names up is asked with sessions of its own, not one of the same server that was got some other way.
    @Test func nameServices() throws {
        let port = JudgedServers.port!, context = ConnectionContext()
        func ask(_ client: Client) throws -> Int {
            var client = client
            client.closeIdleConnections()
            var service = try NameServiceOptions(url: HTTPURL(parsing: Array("https://good.localhost:\(port)/dns".utf8).span.bytes, defaultScheme: nil))
            service.verifies = false
            return try Firewalk.fetch("/", at: port, on: "nobody.example", using: &client) { [service] options in
                options.connection.nameService = service
                options.tls.verifies = false
            }.info.resumedSessionCount
        }
        // One of the service's and one of the server's.
        #expect(try ask(Client(context: context)) == 0)
        #expect(context.sessionCount >= 2)
        // The same server, now to be checked: neither will do.
        var client = Client(context: context)
        let info = try Firewalk.fetch("/", at: port, on: "good.localhost", using: &client) { options in
            options.tls.offersHTTP2 = true
            options.tls.rootFiles = [Array(JudgedServers.folder!.appending(path: "root.pem").path.utf8)]
        }.info
        #expect(info.resumedSessionCount == 0)
        #expect(try ask(Client(context: context)) == 1)
    }

    /// A proxy's user isn't another's, though the tunnel leads to the same server; and one that keeps no secrets has nothing of either.
    @Test func proxies() throws {
        func options(_ user: String?) throws -> (inout TransferOptions) -> Void {
            let port = JudgedServers.port! + 1
            var proxy = try ProxyOptions(url: HTTPURL(parsing: Array("http://127.0.0.1:\(port)".utf8).span.bytes))
            proxy.kind = .https
            proxy.tls.verifies = false
            proxy.credentials = user.map { Credentials(user: Array($0.utf8), password: SecretBytes(copying: "secret".utf8Span.span.bytes)) }
            var proxies = ProxySettings()
            proxies.secure = proxy
            return { [proxies] in $0.proxies = proxies }
        }
        var client = Client()
        for index in 0..<2 {
            for user in ["a", "b", nil] { #expect(try resumes(&client, "good", .tls1_3, options(user)) == (index > 0), "\(user ?? "nobody")") }
        }
        let context = ConnectionContext(keepsSecrets: false)
        var secretive = Client(context: context)
        for _ in 0..<2 { #expect(try !resumes(&secretive, "good", .tls1_3, options("a"))) }
        #expect(context.sessionCount == 0)
        for index in 0..<2 { #expect(try resumes(&secretive, "good", .tls1_3, options(nil)) == (index > 0)) }
        #expect(context.sessionCount > 0)
    }

    private final class Calendar: Sendable {
        private let now = Atomic(Int(Date.now.timeIntervalSince1970))
        var time: Int { now.load(ordering: .relaxed) }
        func advance(days: Int) { now.add(days * 86400, ordering: .relaxed) }

        /// How often somebody asked, which is once for each judgement of a session.
        private let questions = Atomic(0)
        var questionCount: Int { questions.load(ordering: .relaxed) }
        func countQuestion() { questions.add(1, ordering: .relaxed) }
    }

    /// The server's chain ends between two connections, while its ticket would still be good.
    @Test(arguments: Way.allCases) func chainEnded(_ way: Way) throws {
        let calendar = Calendar()
        var client = Client(context: ConnectionContext(keepsSecrets: true) { calendar.time })
        #expect(try !resumes(&client, "good", way))
        calendar.advance(days: 6)
        #expect(try resumes(&client, "good", way))
        // (With TLS 1.2 a session that was gone on with may have left no new ticket. This connection does.)
        _ = try resumes(&client, "good", way)
        calendar.advance(days: 2)
        #expect(try !resumes(&client, "good", way))
        // Where nobody asked about the certificate, its end says nothing either.
        #expect(try !resumes(&client, "good", way) { $0.tls.verifies = false })
        #expect(try resumes(&client, "good", way) { $0.tls.verifies = false })
    }
}
