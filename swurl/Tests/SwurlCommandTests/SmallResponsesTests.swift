import Bytes
import BytesTesting
import HTTPBytes
import SwurlCore
import Testing

/// Many small responses on one HTTP/2 connection over TLS, which a client waits for a few of at once: from a server that stops answering so fast. From then on each
/// response is sent only once the one before it has arrived, so a client that waited for more would wait for ever.
///
/// The bytes are a ``ScriptedServer``'s; Tests/Servers/http2-proxy puts TLS around them.
@Suite(.enabled(if: ProxyHTTP2.isRunning, "The servers aren't running (mise run test starts them)")) struct SmallResponsesTests {
    enum Ending: CaseIterable { case oneByOne, farewell }

    private static let count = 400, fastCount = 280, groupCount = 8, parallelCount = 16
    private static let text = String(repeating: "a", count: 700)

    private static func response(_ stream: UInt32) -> [UInt8] { HTTP2Script.head(stream) + HTTP2Script.data(stream, text) }
    private static func stream(_ index: Int) -> UInt32 { UInt32(2 * index + 1) }

    private static func scripts(_ ending: Ending) -> [[ScriptedServer.Step]] {
        let start: [ScriptedServer.Step] = [.readHead, .send(HTTP2Script.settings)]
        var fast = start
        for first in stride(from: 0, to: fastCount, by: groupCount) {
            let indices = first..<(first + groupCount)
            fast += [.readStream(stream(indices.last!)), .send(indices.flatMap { response(stream($0)) })]
        }
        // The rest, on this connection or on one of its own: the server says goodbye while the client waits for more of them.
        let isSame = ending == .oneByOne
        var slow = isSame ? [] : start
        for index in fastCount..<count {
            let stream = stream(isSame ? index : index - fastCount)
            slow += [.readStream(stream), .send(response(stream)), .wait(index)]
        }
        slow.append(.waitForClose)
        guard !isSame else { return [fast + slow] }
        let last = stream(fastCount - 1)
        let farewell = HTTP2Script.frame(7, 0, 0, (0..<4).map { UInt8(truncatingIfNeeded: last >> (24 - 8 * $0)) } + [0, 0, 0, 0])
        return [fast + [.wait(fastCount - 1), .send(farewell), .waitForClose], slow]
    }

    private final class Receiver: ParallelHandler {
        var byteCount = 0
        func receiveField(_: HTTPFieldView) {}
        func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
        func receiveBody(_ bytes: RawSpan) throws(TransferError) { byteCount += bytes.byteCount }
        func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
        func flush() throws(TransferError) {}
    }

    /// Lets the server go on with each response that's over.
    private final class Supply: ParallelSupply {
        let url: HTTPURL, options: TransferOptions, gates: ScriptedServer.Gates
        var receivers: [Receiver] = [], failures: [TransferError] = [], endedCount = 0

        init(_ url: HTTPURL, _ options: TransferOptions, _ gates: ScriptedServer.Gates) { (self.url, self.options, self.gates) = (url, options, gates) }

        func nextTransfer() -> ParallelNext {
            guard receivers.count < count else { return .none }
            receivers.append(Receiver())
            return .transfer(ParallelTransfer(url, options, handler: receivers.last!))
        }

        func didEnd(_: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
            if let failure { failures.append(failure) }
            gates.open(endedCount)
            endedCount += 1
            return .done
        }

        func didAbandon(_: ParallelTransfer) {}
        func tick(_: ParallelProgress) {}
    }

    @Test(.timeLimit(.minutes(1)), arguments: Ending.allCases) func everyResponseArrives(_ ending: Ending) throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start(Self.scripts(ending))
        var options = TransferOptions(), limits = ParallelLimits()
        options.tls.verifies = false
        options.tls.offersHTTP2 = true
        limits.maximumCount = Self.parallelCount
        let supply = try Supply(HTTPURL(parsing: Array("https://p\(server.port).localhost:\(ProxyHTTP2.port)/".utf8).span.bytes), options, gates)
        try #require(ParallelClient(Client(), limits)).run(supply)
        #expect(supply.failures.isEmpty && supply.endedCount == Self.count)
        #expect(supply.receivers.allSatisfy { $0.byteCount == Self.text.utf8.count })
    }
}
