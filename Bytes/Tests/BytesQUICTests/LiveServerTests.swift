#if canImport(Darwin)
import Bytes
import BytesQUIC
import BytesTLS
import Darwin
import Foundation
import Testing

// A check against real servers, on this machine only and not part of the suite: `QUIC_LIVE=PORT[,PORT…] swift test --filter
// LiveQUICServerTests`, with something like nginx's `listen 127.0.0.1:PORT quic` listening. The handshake to its confirmation, once with
// every group and once without the hybrid. QUIC_LIVE_REFUSES names ports whose servers have only the hybrid.

private let ports = (ProcessInfo.processInfo.environment["QUIC_LIVE"] ?? "").split(separator: ",").compactMap { UInt16($0) }
private let hybridOnly = (ProcessInfo.processInfo.environment["QUIC_LIVE_REFUSES"] ?? "").split(separator: ",").compactMap { UInt16($0) }

@Suite(.enabled(if: !ports.isEmpty, "live: run with QUIC_LIVE=PORT")) struct LiveQUICServerTests {
    @Test(arguments: ports, [true, false]) func handshake(port: UInt16, offersPostQuantumKeyExchange: Bool) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(connected == 0)

        func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        let configuration = TLSClientConfiguration(
            serverName: "localhost", applicationProtocols: [Array("h3".utf8)], offersPostQuantumKeyExchange: offersPostQuantumKeyExchange
        )
        var client = QUICClientConnection(configuration, now: now())
        var sizes: [Int] = [], receivedCount = 0
        let deadline = now() + 5_000_000_000
        while !client.isConfirmed, client.error == nil, now() < deadline {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    var span = MutableRawSpan(_unsafeBytes: bytes)
                    return client.nextDatagram(into: &span, now: now())
                }
                guard count > 0 else { break }
                sizes.append(count)
                try #require(Darwin.send(descriptor, buffer, count, 0) == count, "send: \(errno)")
            }
            let wait = min(client.nextTimeout ?? deadline, deadline)
            var poll = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let time = now()
            if Darwin.poll(&poll, 1, wait > time ? Int32((wait - time) / 1_000_000) + 1 : 0) > 0 {
                let count = recv(descriptor, &buffer, buffer.count, 0)
                try #require(count > 0, "nothing listens on 127.0.0.1:\(port): \(errno)")
                receivedCount += 1
                buffer.withUnsafeMutableBytes { bytes in
                    var span = MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: bytes[..<count]))
                    client.receive(&span, now: now())
                }
            }
            if let timeout = client.nextTimeout, timeout <= now() { client.timeout(now: now()) }
            while let event = client.nextEvent() {
                if event == .certificateDecision { client.acceptCertificate(now: now()) }
            }
        }
        print("port \(port), hybrid \(offersPostQuantumKeyExchange): confirmed \(client.isConfirmed), \(client.cipherSuite.map { "\($0)" } ?? "no suite"), "
            + "sent \(sizes), received \(receivedCount), error \(client.error.map { "\($0)" } ?? "none")")
        #expect(client.isConfirmed == (offersPostQuantumKeyExchange || !hybridOnly.contains(port)))
    }
}
#endif
