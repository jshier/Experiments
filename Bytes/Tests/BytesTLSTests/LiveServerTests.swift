#if canImport(Darwin)
import Bytes
import BytesTLS
import BytesTLSTestSupport
import Darwin
import Foundation
import Testing

// A check against real servers, on this machine only and not part of the suite: `TLS_LIVE=PORT[,PORT…] swift test --filter
// LiveServerTests`, with something like `openssl s_server -www -accept PORT` listening on 127.0.0.1. TLS_LIVE_ALPN names the
// protocols offered (http/1.1 by default), TLS_LIVE_MAX=1.2 offers no newer version. TLS_LIVE_KEYLOG is the file of the server's `-keylogfile`: this side's lines
// must be in it.

private let ports = (ProcessInfo.processInfo.environment["TLS_LIVE"] ?? "").split(separator: ",").compactMap { UInt16($0) }

@Suite(.enabled(if: !ports.isEmpty, "live: run with TLS_LIVE=PORT")) struct LiveServerTests {
    @Test(arguments: ports) func get(port: UInt16) throws { _ = try exchange(port, resuming: nil) }

    /// Then with the tickets of the connection before, over and over: a server that gives any takes them, unless it wants a HelloRetryRequest's group first
    /// and so on, which changes nothing. (`openssl s_server -no_ticket` gives ones that it keeps the session for.)
    @Test(arguments: ports) func resume(port: UInt16) throws {
        var tickets = try exchange(port, resuming: nil).tickets
        guard !tickets.isEmpty else { return } // TLS 1.2, or a server without any.
        for _ in 0..<3 {
            let next = try exchange(port, resuming: tickets.last)
            #expect(next.isResumed)
            tickets = next.tickets
        }
    }

    private func exchange(_ port: UInt16, resuming ticket: TLSSessionTicket?) throws -> (isResumed: Bool, tickets: [TLSSessionTicket]) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(connected == 0, "nothing listens on 127.0.0.1:\(port)")

        let protocols = (ProcessInfo.processInfo.environment["TLS_LIVE_ALPN"] ?? "http/1.1").split(separator: ",").map { Array($0.utf8) }
        let maximum: TLSVersion = ProcessInfo.processInfo.environment["TLS_LIVE_MAX"] == "1.2" ? .tls1_2 : .tls1_3
        var configuration = TLSClientConfiguration(serverName: "localhost", applicationProtocols: protocols, maximumVersion: maximum), tickets: [TLSSessionTicket] = []
        configuration.requestsTickets = true
        if let ticket { check(configuration.resume(ticket, now: 1_000_000)) }
        let logged = LoggedLines()
        configuration.keyLog = logged.log
        var tls = TLSClientConnection(configuration)
        func send(_ bytes: [UInt8]) throws {
            guard !bytes.isEmpty else { return }
            try #require(Darwin.send(descriptor, bytes, bytes.count, 0) == bytes.count)
        }
        var waiting: [UInt8] = [], answer: [UInt8] = []
        var isSent = false
        while tls.status != .peerClosed {
            try send(tls.written())
            if tls.status == .connected, !isSent {
                isSent = true
                let suite = tls.tls12CipherSuite.map { "\($0)" } ?? "\(tls.cipherSuite!)"
                print("port \(port): \(tls.version!) \(suite), ALPN \(tls.applicationProtocol.map { String(decoding: $0, as: UTF8.self) } ?? "none"), "
                    + "\(tls.certificateChain.count) certificates\(tls.isResumed ? ", resumed" : "")")
                if tls.applicationProtocol == Array("h2".utf8) { break } // The handshake is what's checked.
                try send(tls.written(Array("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)))
            }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = recv(descriptor, &buffer, buffer.count, 0)
            try #require(count >= 0, "recv: \(errno)")
            if count == 0 { break }
            waiting += buffer.prefix(count)
            answer += try tls.received(&waiting, room: 100_000)
            if tls.status == .certificateDecision {
                #expect(ticket == nil)
                try tls.acceptCertificate()
                answer += try tls.received(&waiting, room: 100_000)
            }
            tickets += tls.takeTickets(at: 0)
        }
        if tls.applicationProtocol != Array("h2".utf8) {
            print("port \(port): \(answer.count) bytes, \(String(decoding: answer.prefix { $0 != 13 }, as: UTF8.self)), close_notify: \(tls.status == .peerClosed)")
            #expect(answer.starts(with: Array("HTTP/1.".utf8)))
        }
        tls.close()
        _ = try? send(tls.written())
        if let path = ProcessInfo.processInfo.environment["TLS_LIVE_KEYLOG"] {
            let theirs = try Set(String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map { $0.lowercased() })
            #expect(logged.lines.count == (tls.version == .tls1_2 ? 1 : 5) && logged.lines.allSatisfy { theirs.contains($0.lowercased()) })
            print("port \(port): \(logged.lines.count) lines of the key log are the server's")
        }
        return (tls.isResumed, tickets)
    }
}
#endif
