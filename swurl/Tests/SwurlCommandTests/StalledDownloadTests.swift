import Bytes
import BytesSockets
import BytesTesting
import HTTPBytes
import SwurlCore
import Testing

/// Large downloads over TLS whose servers stop in the middle: what has come is handed on though a batch isn't full (``ReceiveBatching``). Each piece is sent only
/// once the one before it has arrived, so a client that waited for more would wait for ever.
///
/// The bytes are a ``ScriptedServer``'s; Tests/Servers/http2-proxy puts TLS around them.
@Suite(.enabled(if: ProxyHTTP2.isRunning, "The servers aren't running (mise run test starts them)")) struct StalledDownloadTests {
    enum Framing: CaseIterable { case length, chunks, untilClose, streams }

    /// Much, for the client to see a fast server, then pieces around the sizes of batches and buffers.
    private static let pieces = [3_000_000, 1, 15000, 16500, 1, 40000, 70000, 200_000, 5, 2_000_000, 100]

    private static func steps(_ framing: Framing) -> [ScriptedServer.Step] {
        let total = pieces.reduce(0, +)
        var steps: [ScriptedServer.Step] = [.readHead]
        switch framing {
        case .length: steps.append(.send(Array("HTTP/1.1 200 OK\r\nContent-Length: \(total)\r\n\r\n".utf8)))
        case .chunks: steps.append(.send(Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)))
        case .untilClose: steps.append(.send(Array("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8)))
        case .streams: steps.append(.send(HTTP2Script.settings + HTTP2Script.head(1)))
        }
        for (index, count) in pieces.enumerated() {
            let isLast = index == pieces.count - 1
            var bytes: [UInt8] = []
            switch framing {
            case .length, .untilClose: bytes = [UInt8](repeating: 0x61, count: count)
            case .chunks: bytes = Array("\(String(count, radix: 16))\r\n".utf8) + [UInt8](repeating: 0x61, count: count) + Array((isLast ? "\r\n0\r\n\r\n" : "\r\n").utf8)
            case .streams:
                for start in stride(from: 0, to: count, by: 16384) {
                    bytes += HTTP2Script.frame(0, isLast && start + 16384 >= count ? 1 : 0, 1, [UInt8](repeating: 0x61, count: min(16384, count - start)))
                }
            }
            steps.append(.send(bytes))
            if !isLast { steps.append(.wait(index)) }
        }
        return steps + [framing == .untilClose ? .close : .waitForClose]
    }

    /// Lets the server go on with each piece.
    private final class Receiver: ParallelHandler {
        let gates: ScriptedServer.Gates
        var byteCount = 0
        private var next = 0, end = pieces[0]

        init(_ gates: ScriptedServer.Gates) { self.gates = gates }

        func receiveField(_: HTTPFieldView) {}
        func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
        func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
        func flush() throws(TransferError) {}

        func receiveBody(_ bytes: RawSpan) throws(TransferError) {
            byteCount += bytes.byteCount
            while byteCount >= end, next < pieces.count - 1 {
                gates.open(next)
                next += 1
                end += pieces[next]
            }
        }
    }

    /// The blocking client takes a handler by value.
    private struct Relay: ~Copyable, ResponseHandler, TransferObserver {
        let receiver: Receiver
        mutating func receiveField(_: HTTPFieldView) {}
        mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
        mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { try receiver.receiveBody(bytes) }
        mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
        mutating func flush() throws(TransferError) {}
    }

    private final class Supply: ParallelSupply {
        var transfer: ParallelTransfer?
        var failure: TransferError?

        init(_ transfer: ParallelTransfer) { self.transfer = transfer }

        func nextTransfer() -> ParallelNext {
            defer { transfer = nil }
            return transfer.map { .transfer($0) } ?? .none
        }

        func didEnd(_: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
            self.failure = failure
            return .done
        }

        func didAbandon(_: ParallelTransfer) {}
        func tick(_: ParallelProgress) {}
    }

    @Test(.timeLimit(.minutes(1)), arguments: Framing.allCases, [false, true]) func everyPieceArrives(_ framing: Framing, inParallel: Bool) throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([Self.steps(framing)])
        let url = try HTTPURL(parsing: Array("https://p\(server.port).localhost:\(ProxyHTTP2.port)/".utf8).span.bytes)
        var options = TransferOptions()
        options.assumedReceiveRate = 1 << 20
        options.tls.verifies = false
        options.tls.offersHTTP2 = framing == .streams
        let receiver = Receiver(gates)
        if inParallel {
            let supply = Supply(ParallelTransfer(url, options, handler: receiver))
            let client = try #require(ParallelClient(Client(), ParallelLimits()))
            client.run(supply)
            #expect(supply.failure == nil)
        } else {
            var client = Client(), relay = Relay(receiver: receiver), info = TransferInfo()
            try client.perform(url, options, handler: &relay, info: &info)
        }
        #expect(receiver.byteCount == Self.pieces.reduce(0, +))
    }
}
