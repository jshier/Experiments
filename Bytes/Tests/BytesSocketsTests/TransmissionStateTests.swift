import BytesSockets
import Darwin
import Testing

struct TransmissionStateTests {
    /// Two ends of a TCP connection over loopback.
    private final class Pair {
        let own: Int32, other: Int32

        init() throws {
            let listener = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM))
            defer { close(listener) }
            own = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM))
            #expect(SocketAddress.loopback(v6: false, port: 0).bind(listener) && listen(listener, 1) == 0)
            #expect(SocketAddress.loopback(v6: false, port: UInt16(SocketAddress.described(listener, peer: false).port)).connect(own))
            other = accept(listener, nil, nil)
            try #require(other >= 0)
        }

        deinit {
            close(own)
            close(other)
        }
    }

    /// The answer says that the question has arrived.
    @Test func acknowledged() throws {
        let pair = try Pair()
        var bytes = [UInt8](repeating: 0, count: 10)
        #expect(send(pair.own, bytes, 5, 0) == 5 && recv(pair.other, &bytes, 5, MSG_WAITALL) == 5)
        #expect(send(pair.other, bytes, 3, 0) == 3 && recv(pair.own, &bytes, 3, MSG_WAITALL) == 3)
        let state = try #require(TransmissionState(of: pair.own))
        #expect(state.unacknowledgedByteCount == 0 && !state.isUnderWay && state.retransmissionCount == 0)
    }

    /// The other end's network is gone: an interface that's down.
    @Test func nobodyIsThere() throws {
        let pair = try Pair()
        try #require(SocketOptions.bind(pair.other, AF_INET, toInterface: if_nametoindex("gif0")))
        #expect(send(pair.own, "12345", 5, 0) == 5)
        let state = try #require(TransmissionState(of: pair.own))
        #expect(state.unacknowledgedByteCount == 5 && state.isUnderWay)
    }

    @Test func noTCP() {
        var ends: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        #expect(TransmissionState(of: ends[0]) == nil && TransmissionState(of: -1) == nil)
        for end in ends { close(end) }
    }
}
