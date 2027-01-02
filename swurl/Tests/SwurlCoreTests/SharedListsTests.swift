import BytesTesting
import SwurlCore
import Testing

/// What clients with one ``TransferOptions`` have in common, each on a thread of its own, and an app beside them: nothing but the lists' own locks keeps them apart.
@Suite struct SharedListsTests {
    private static let now = 1_800_000_000, taskCount = 8, hostCount = 200

    private static func inParallel(_ body: @escaping @Sendable (_ host: [UInt8], _ isFirst: Bool) -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            for task in 0..<taskCount {
                group.addTask(executorPreference: OwnThreads.executor) { for index in 0..<hostCount { body(Array("host-\(index % 50)-\(task).test".utf8), index == 0) } }
            }
        }
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func strictHosts() async {
        let hosts = StrictHosts(), field = Array("max-age=60; includeSubDomains".utf8), gone = Array("max-age=0".utf8)
        await Self.inParallel { host, isFirst in
            hosts.receive(field.span.bytes, host: host.span.bytes, now: Self.now)
            let isKnown = hosts.contains(host.span.bytes, now: Self.now)
            #expect(isKnown)
            if isFirst { hosts.load(Array("a.test \"20300101 00:00:00\"\n.b.test \"unlimited\"\n".utf8), now: Self.now) }
            hosts.receive(gone.span.bytes, host: host.span.bytes, now: Self.now)
            hosts.receive(field.span.bytes, host: host.span.bytes, now: Self.now)
            #expect(hosts.contents(now: Self.now).bytes.count > 100 && hosts.changeCount > 0)
        }
        // Each is there once, and no task's went missing.
        let lines = String(decoding: hosts.serialized(), as: UTF8.self).split(separator: "\n").dropFirst(2)
        #expect(lines.count == Self.taskCount * 50 + 2 && Set(lines).count == lines.count)
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func alternatives() async {
        let services = AlternativeServices(), field = Array("h3=\":8443\"; ma=60, h2=\"other.test:443\"".utf8), clear = Array("clear".utf8)
        await Self.inParallel { host, _ in
            services.receive(field.span.bytes, host: host.span.bytes, port: 443, version: .http2, now: Self.now)
            let port = services.alternative(to: host.span.bytes, 443, from: [.http2], allowing: [.http3], now: Self.now)?.port
            #expect(port == 8443)
            services.receive(clear.span.bytes, host: host.span.bytes, port: 443, version: .http2, now: Self.now)
            services.receive(field.span.bytes, host: host.span.bytes, port: 443, version: .http2, now: Self.now)
            #expect(services.contents(now: Self.now).bytes.count > 100 && services.changeCount > 0)
        }
        #expect(String(decoding: services.serialized(), as: UTF8.self).split(separator: "\n").count == 2 + 2 * Self.taskCount * 50)
    }
}
