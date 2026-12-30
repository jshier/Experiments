@unsafe @preconcurrency import Benchmark
import Bytes
import BytesBenchmarking
import SwingCore

/// A run whose packets are answered by nobody but this: all that swing does for a packet besides asking the system.
final class Exchange {
    private var session: PingSession
    private var reply: [UInt8]
    private var time: UInt64 = 1_000_000_000
    /// An IPv4 header's bytes before the message; none for IPv6, whose sockets don't tell of it.
    private let headerByteCount: Int
    private let peer: Endpoint

    init(byteCount: Int, isFlood: Bool = false, isIPv6: Bool = false) {
        var settings = PingSettings()
        settings.byteCount = byteCount
        settings.isFlood = isFlood
        (headerByteCount, peer) = isIPv6 ? (0, Endpoint(IPAddress(ipv6: 0xFE80 << 112 | 1), zone: Array("lo0".utf8))) : (20, Endpoint(IPAddress(ipv4: 0x7F00_0001)))
        session = PingSession(settings, host: Array("localhost".utf8), destination: peer, identifier: 1)
        reply = [UInt8](repeating: 0, count: headerByteCount + 8 + byteCount)
        if isIPv6 { reply[0] = 129 } else { (reply[0], reply[8]) = (0x45, 64) }
        // The arrays get as large as they will be.
        run(1000)
    }

    /// All but its kind, which is a reply's.
    private static func copy(_ message: borrowing RawSpan, to reply: inout [UInt8], at offset: Int) {
        reply.withUnsafeMutableBytes { reply in message.withUnsafeBytes { UnsafeMutableRawBufferPointer(rebasing: reply[(offset + 1)...]).copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[1...])) } }
    }

    func run(_ count: Int) {
        let wallTime = WallTime(seconds: 1_700_000_000, microseconds: 250_000)
        for _ in 0..<count {
            session.prepare(at: wallTime)
            Self.copy(session.packet.message, to: &reply, at: headerByteCount)
            session.didSend(at: time, wallTime, byteCount: reply.count - headerByteCount, failed: false)
            session.restart(at: time)
            time += 40000
            let isWhole = session.receive(reply.span.bytes, Envelope(from: peer, arrival: time, hopLimit: headerByteCount == 0 ? 64 : nil), now: time, wallTime) { _ in [] }
            precondition(isWhole && !session.output.isEmpty)
            session.output.removeAll(keepingCapacity: true)
        }
    }
}

/// What a setup makes for the runs after it.
final class Lazy<Value>: @unchecked Sendable {
    private var stored: Value?
    var value: Value { stored! }
    func make(_ body: () -> Value) { if stored == nil { stored = body() } }
}

let benchmarks: @Sendable () -> Void = {
    for (name, byteCount, isFlood, isIPv6) in [
        ("56_bytes", 56, false, false), ("1400_bytes", 1400, false, false), ("flood", 56, true, false), ("56_bytes_IPv6", 56, false, true), ("1400_bytes_IPv6", 1400, false, true),
    ] {
        let exchange = Lazy<Exchange>()
        Benchmark("Exchange:1000_packets_\(name)", configuration: .init(
            metrics: [.mallocCountTotal, .instructions], warmupIterations: 1, maxDuration: .seconds(1), maxIterations: 100,
            thresholds: [.mallocCountTotal: .init(absolute: [.p90: 0]), .instructions: .init(relative: [.p90: 5])]
        )) { benchmark in
            for _ in benchmark.scaledIterations { exchange.value.run(1000) }
        } setup: {
            exchange.make { Exchange(byteCount: byteCount, isFlood: isFlood, isIPv6: isIPv6) }
        }
    }

    BenchmarkLimit.enforce()
}
