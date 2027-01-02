import BytesSockets
import BytesTestSupport
import Darwin
import Testing

/// Descriptors that programs started later don't get.
struct DescriptorsTests {
    private static func isClosedOnExec(_ descriptor: Int32) -> Bool { fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0 }

    @Test(arguments: [AF_INET, AF_INET6, AF_UNIX], [SOCK_STREAM, SOCK_DGRAM]) func `a socket`(family: Int32, type: Int32) throws {
        let descriptor = try #require(Descriptors.openSocket(family, type))
        defer { close(descriptor) }
        #expect(Self.isClosedOnExec(descriptor) && SocketOptions.value(descriptor, SOL_SOCKET, SO_TYPE) == type)
    }

    /// (Everybody may have one of these.)
    @Test func `a socket for another protocol`() throws {
        let descriptor = try #require(Descriptors.openSocket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP))
        defer { close(descriptor) }
        #expect(Self.isClosedOnExec(descriptor))
    }

    /// The flag isn't the listener's to give.
    @Test func `an accepted socket`() throws {
        let listener = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM)), client = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM))
        defer { for descriptor in [listener, client] { close(descriptor) } }
        #expect(SocketAddress.loopback(v6: false, port: 0).bind(listener) && listen(listener, 1) == 0)
        let port = UInt16(SocketAddress.described(listener, peer: false).port)
        #expect(SocketAddress.loopback(v6: false, port: port).connect(client))
        let accepted = try #require(Descriptors.acceptSocket(from: listener))
        defer { close(accepted) }
        #expect(Self.isClosedOnExec(accepted) && SocketAddress.described(accepted, peer: true) == SocketAddress.described(client, peer: false))
        #expect(OpenSockets.closedOnExec(SOCK_STREAM, localPort: port) == [true, true] && OpenSockets.closedOnExec(SOCK_STREAM, peerPort: port) == [true])
        // Nobody else.
        SocketOptions.setNonblocking(listener, true)
        #expect(Descriptors.acceptSocket(from: listener) == nil && errno == EAGAIN)
    }

    @Test func `a pipe`() throws {
        let ends = try #require(Descriptors.openPipe())
        #expect(Self.isClosedOnExec(ends.reader) && Self.isClosedOnExec(ends.writer))
        #expect(write(ends.writer, [7], 1) == 1)
        close(ends.writer)
        var bytes: [UInt8] = [0, 0]
        #expect(read(ends.reader, &bytes, 2) == 1 && bytes[0] == 7 && read(ends.reader, &bytes, 2) == 0)
        close(ends.reader)
    }

    @Test func `a call's end`() throws {
        let call = try #require(BlockingCall { 7 })
        #expect(Self.isClosedOnExec(call.descriptor))
        #expect(waitUntilReady(call.descriptor, for: Int16(POLLIN), .none) != 0 && call.takeResult() == 7)
    }

    @Test func `errno says why not`() {
        errno = 0
        #expect(Descriptors.openSocket(-1, SOCK_STREAM) == nil && errno != 0)
        errno = 0
        #expect(Descriptors.acceptSocket(from: -1) == nil && errno == EBADF)
    }
}
