import BytesTesting
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// Which connection a request goes on, by what was chosen for it (``ConnectionOptions/Way``, ``ConnectionOptions/Terms``).
struct ChosenConnectionTests {
    /// How a request gets to its server.
    enum Course: CaseIterable, Sendable {
        /// By the URL alone: no route is made to find its connection.
        case direct
        /// By `--connect-to`, or through a proxy: one is.
        case elsewhere, proxied
    }

    /// Another choice than the usual one, for one member of what decides.
    private struct Change {
        let member: String
        let apply: (inout ConnectionOptions) -> Void

        init<Value>(_ member: String, _ path: WritableKeyPath<ConnectionOptions, Value>, _ value: Value) {
            self.member = member
            apply = { $0[keyPath: path] = value }
        }
    }

    private static func changes(socketPath: String) -> [Change] {
        var end = LocalEnd()
        let isEnd = end.setInterface(bytes("host!127.0.0.1"))
        #expect(isEnd)
        return [
            Change("localEnd", \.way.localEnd, end), Change("announcement", \.way.announcement, ClientAnnouncement()), Change("unixSocketPath", \.way.unixSocketPath, bytes(socketPath)),
            Change("family", \.terms.family, .v4), Change("trafficClass", \.terms.trafficClass, 0x20),
        ]
    }

    /// One that answers whatever comes, and another on a socket with a path.
    private struct Servers {
        let server: ScriptedServer, other: ScriptedServer, socketPath: String
        private let directory: TemporaryDirectory

        init() throws {
            directory = try TemporaryDirectory(prefix: "swurl")
            server = try ScriptedServer()
            socketPath = directory.path("s").path
            other = try ScriptedServer(.unix(path: socketPath))
            for server in [server, other] { server.start(Array(repeating: answer(http(), http(), http(), http()), count: 100)) }
        }

        func options(_ course: Course) throws -> TransferOptions {
            var options = TransferOptions()
            switch course {
            case .direct: break
            case .elsewhere: options.connection.routes = [.init(host: bytes("a.test"), port: 0, targetHost: bytes("127.0.0.1"), targetPort: server.port)]
            case .proxied:
                var proxies = ProxySettings()
                proxies.plain = try ProxyOptions(url: HTTPURL(parsing: bytes("http://127.0.0.1:\(server.port)").span.bytes))
                options.proxies = proxies
            }
            return options
        }

        func url(_ course: Course) throws -> HTTPURL { try HTTPURL(parsing: bytes(course == .direct ? "http://127.0.0.1:\(server.port)/" : "http://a.test/").span.bytes) }

        func stop() {
            _ = server.stop()
            _ = other.stop()
            directory.remove()
        }
    }

    /// What was added to what decides, and isn't tried here, would fail this.
    @Test func everyMemberIsTried() {
        let members = [Mirror(reflecting: ConnectionOptions().way), Mirror(reflecting: ConnectionOptions().terms)].flatMap { $0.children.compactMap(\.label) }
        #expect(Self.changes(socketPath: "s").map(\.member) == members)
    }

    /// Each makes another connection, and finds it again; so does a request without it.
    @Test(arguments: Course.allCases) func oneAfterTheOther(_ course: Course) throws {
        let servers = try Servers(), url = try servers.url(course), usual = try servers.options(course)
        defer { servers.stop() }
        for change in Self.changes(socketPath: servers.socketPath) {
            let client = Client()
            var changed = usual
            change.apply(&changed.connection)
            func isNew(_ options: TransferOptions) throws -> Bool { try !client.response(to: url, options, atMost: 100).metrics.isConnectionReused }
            #expect(try isNew(usual))
            // (A proxy is somewhere else than the server with the path.)
            #expect(try isNew(changed) == !(course == .proxied && change.member == "unixSocketPath"), "\(change.member)")
            #expect(try !isNew(usual), "\(change.member)")
            #expect(try !isNew(changed), "\(change.member)")
        }
    }

    /// The same where several are under way at once.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: Course.allCases) func sideBySide(_ course: Course) async throws {
        let servers = try Servers(), url = try servers.url(course), usual = try servers.options(course)
        for change in Self.changes(socketPath: servers.socketPath) {
            let client = AsyncClient()
            var changed = usual
            change.apply(&changed.connection)
            func isNew(_ options: TransferOptions) async throws -> Bool { try await !client.response(to: url, options).metrics.isConnectionReused }
            #expect(try await isNew(usual))
            #expect(try await isNew(changed) == !(course == .proxied && change.member == "unixSocketPath"), "\(change.member)")
            #expect(try await !isNew(usual), "\(change.member)")
            #expect(try await !isNew(changed), "\(change.member)")
        }
        servers.stop()
    }

    /// The family has curl's rule: who names none takes any, and who names one takes only what was made for it. What else there is must be the same.
    @Test func terms() {
        func terms(_ family: ConnectionOptions.Family, _ trafficClass: Int32 = 0) -> ConnectionOptions.Terms {
            var options = ConnectionOptions()
            (options.family, options.trafficClass) = (family, trafficClass)
            return options.terms
        }
        for family in [ConnectionOptions.Family.any, .v4, .v6] {
            for other in [ConnectionOptions.Family.any, .v4, .v6] {
                #expect(terms(family).areMet(by: terms(other)) == (family == .any || family == other))
                #expect(!terms(family, 1).areMet(by: terms(other)) && !terms(family).areMet(by: terms(other, 1)))
            }
        }
    }
}
