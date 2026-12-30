import Bytes
import BytesSockets
import BytesTesting
import Darwin
import HTTPBytes
import SwurlCore
import Testing

/// How fast an upload is, by what arrives of it.
struct ArrivalTests {
    /// The system took all of it at once: what the server acknowledges is progress, up to the request's last byte.
    @Test func overTCP() {
        var arrival = Arrival()
        // (What the connection had carried before says nothing.)
        #expect(arrival.didArrive(5000, of: 5000, uploaded: 0, isAllGone: true) == 0)
        #expect(arrival.didArrive(6000, of: 105_000, uploaded: 100_000, isAllGone: true) == 1000)
        #expect(arrival.didArrive(50000, of: 105_000, uploaded: 100_000, isAllGone: true) == 45000)
        // Others' bytes come after them.
        #expect(arrival.didArrive(150_000, of: 200_000, uploaded: 100_000, isAllGone: true) == 100_000)
        #expect(arrival.didArrive(200_000, of: 200_000, uploaded: 100_000, isAllGone: true) == 100_000)
    }

    /// Some were handed on, and wait for others to be sent.
    @Test func unsent() {
        var arrival = Arrival()
        #expect(arrival.didArrive(0, of: 1000, uploaded: 5000, isAllGone: false) == 0)
        #expect(arrival.didArrive(3000, of: 5000, uploaded: 5000, isAllGone: false) == 3000)
        #expect(arrival.didArrive(9000, of: 9000, uploaded: 5000, isAllGone: true) == 9000)
        #expect(arrival.didArrive(12000, of: 12000, uploaded: 5000, isAllGone: true) == 9000)
    }

    @Test func overQUIC() {
        var arrival = Arrival()
        #expect([0, 10, nil, 20, nil].map { arrival.didArrive($0) } == [0, 10, 10, 20, 20])
    }
}

/// The same with a server, in real time.
@Suite(.bulk, .ownThreads(timeLimit: .minutes(1))) struct UploadSpeedBulkTests {
    /// It reads steadily, for longer than the limit for silence, what the system took from us long ago; or it stops, and so does the request.
    @Test(arguments: [false, true]) func upload(stops: Bool) async throws {
        let listener = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM))
        try #require(SocketAddress.loopback(v6: false, port: 0).bind(listener) && listen(listener, 1) == 0)
        let url = try HTTPURL(parsing: Array("http://127.0.0.1:\(SocketAddress.described(listener, peer: false).port)/".utf8).span.bytes), client = AsyncClient(context: ConnectionContext())
        var options = TransferOptions.api()
        options.pacing.slowSeconds = 3
        options.request.kind = .put
        options.request.body = .bytes([UInt8](repeating: 0x61, count: 1 << 20))
        async let answer = client.response(to: url, options)
        let descriptor = await Self.accept(listener), server = Task(executorPreference: OwnThreads.executor) {
            var count = 0, bytes = [UInt8](repeating: 0, count: 5000)
            while count < (stops ? 200_000 : 1 << 20) {
                let read = recv(descriptor, &bytes, bytes.count, 0)
                if read <= 0 { return }
                count += read
                usleep(50000)
            }
            if !stops { _ = SocketCalls.send(Array("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nb".utf8).span.bytes, to: descriptor) }
        }
        let body = try? await answer.body
        #expect(body == (stops ? nil : [0x62]))
        await server.value
        for descriptor in [descriptor, listener] { close(descriptor) }
    }

    private static func accept(_ listener: Int32) async -> Int32 { Darwin.accept(listener, nil, nil) }
}
