import Benchmark
import Bytes
import BytesTestSupport
import HTTP3
import HTTPBytes
import WebTransport

// WebTransportSession on its HTTP/3 connection against a script, no QUIC: one session for all iterations, with limits both ways, so that its capsules are written, too.
// Per iteration 10,000 datagrams of 1,000 bytes either way (copied out, as QUIC's queue does, and looked at where they are), or 10,000 streams of 1,000 bytes, a header, a write
// or a read, and an end each.

struct WebTransportFixture: ~Copyable {
    private var connection: HTTP3ClientConnection
    private var session: WebTransportSession
    private var nextStream: UInt64 = 14, nextPeerStream: UInt64 = 15
    private let datagram: [UInt8] = [0] + [UInt8](repeating: 1, count: 1_000)
    private let streamHeader: [UInt8] = [0x40, 0x54, 0]
    private var buffer = ByteBuffer(capacity: 2_048)

    init() {
        var options = WebTransportOptions(), http3 = HTTP3ClientOptions()
        options.maximumUnreadByteCount = 1 << 20
        options.maximumBidirectionalStreamCount = 100
        options.maximumUnidirectionalStreamCount = 100
        options.prepare(&http3)
        var connection = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10), options: http3)
        // Extended CONNECT, datagrams, draft 17; 2⁶¹ bytes, 2⁵⁹ streams one way.
        let settings: [UInt8] = [8, 1, 0x33, 1, 0xA0, 0xB8, 0x93, 0x3B, 1, 0x6B, 0x61, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0x6B, 0x64, 0xC8, 0, 0, 0, 0, 0, 0, 0]
        var consumed = 0
        let control: [UInt8] = [0, 4, UInt8(settings.count)] + settings
        _ = try! connection.next(in: control.span.bytes, isFinished: false, on: HTTP3StreamID(3), consumed: &consumed)
        session = try! WebTransportSession(opening: HTTP3StreamID(0), on: &connection, transport: WebTransportTransport(takesDatagrams: true, hasReliableReset: true),
                                           authority: ("example.com" as StaticString).bytes, path: ("/" as StaticString).bytes, options: options)
        let head: [UInt8] = [1, 3, 0, 0, 0xD9]
        var start = 0
        establishing: while true {
            var consumed = 0
            switch try! connection.next(in: head.span.bytes.extracting(droppingFirst: start), isFinished: false, on: HTTP3StreamID(0), consumed: &consumed) {
            case let .headEnd(_, head): _ = try! session.receive(head)
            case .needsMore: break establishing
            default: break
            }
            start += consumed
        }
        self.connection = connection
        precondition(session.state == .open && session.hasLimits)
    }

    mutating func datagramsReceived(_ count: Int) -> Int {
        var total = 0
        let bytes = datagram.span.bytes
        do throws(HTTP3Error) {
            for _ in 0..<count {
                if let payload = try session.receiveDatagram(bytes) { total &+= payload.byteCount }
            }
        } catch { return -1 }
        return total
    }

    mutating func datagramsSent(_ count: Int) -> Int {
        var total = 0
        let payload = datagram.span.bytes.extracting(droppingFirst: 1)
        for _ in 0..<count {
            buffer.removeAll()
            buffer.fill { session.writeDatagramHeader(to: &$0) }
            buffer.append(copying: payload)
            total &+= buffer.unreadByteCount
        }
        return total
    }

    mutating func streamsOpened(_ count: Int) -> Int {
        var total = 0
        for _ in 0..<count {
            guard session.mayOpenStream(bidirectional: false) else { return -1 }
            buffer.removeAll()
            var stream = buffer.fill { session.openStream(HTTP3StreamID(nextStream), to: &$0) }
            nextStream &+= 4
            let writable = session.writableByteCount(1_000)
            session.didWrite(writable, on: &stream)
            session.didFinishSending(&stream)
            total &+= writable
        }
        return total
    }

    mutating func streamsAccepted(_ count: Int) -> Int {
        var total = 0
        for _ in 0..<count {
            var consumed = 0
            do {
                guard case let .webTransportStream(opened) = try connection.next(in: streamHeader.span.bytes, isFinished: false, on: HTTP3StreamID(nextPeerStream), consumed: &consumed),
                      case var .accepted(stream) = try session.accept(opened) else { return -1 }
                nextPeerStream &+= 4
                try session.didRead(1_000, on: &stream)
                session.didFinishReceiving(&stream)
                total &+= Int(stream.readByteCount)
            } catch { return -1 }
            if session.needsOutput { send() }
        }
        return total
    }

    private mutating func send() {
        session.frameOutput(on: &connection)
        while let output = nextOutput() {
            let ours = connection.didSend(output.byteCount, on: output.stream)
            if ours > 0 { session.didSend(ours) }
        }
    }

    private func nextOutput() -> (stream: HTTP3StreamID, byteCount: Int)? {
        guard let segment = connection.nextSegment else { return nil }
        return (segment.stream, segment.byteCount)
    }
}

final class WebTransportBox: @unchecked Sendable {
    var fixture = WebTransportFixture()
}

let webTransport = Lazy { WebTransportBox() }

func registerWebTransportBenchmarks() {
    let rows: [(String, String, () -> Int)] = [
        ("WebTransport: 10,000 datagrams received", "WebTransport_datagrams_received", { webTransport.value.fixture.datagramsReceived(10_000) }),
        ("WebTransport: 10,000 datagrams sent", "WebTransport_datagrams_sent", { webTransport.value.fixture.datagramsSent(10_000) }),
        ("WebTransport: 10,000 streams opened", "WebTransport_streams_opened", { webTransport.value.fixture.streamsOpened(10_000) }),
        ("WebTransport: 10,000 streams accepted", "WebTransport_streams_accepted", { webTransport.value.fixture.streamsAccepted(10_000) }),
    ]
    registerClientRows(rows)
}
