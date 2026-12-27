import BytesJSON
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import SwerfTestSupport
import Testing

/// The program against a server that only says states, in an order that makes no test. (In a process of its own: one that crashes is an exit code.)
@Suite(.lightNetworkTurns, .ownThreads(timeLimit: .minutes(1)))
struct HostileServerTests {
    // 1 start, 2 running, 4 end, 9 parameters, 10 streams, 13 results, 14 display, 15 idle, 16 done.
    @Test(arguments: [[1], [1, 2], [2], [4], [13], [14], [16], [1, 13], [1, 14], [15], [9, 1], [9, 1, 2], [9, 13], [9, 14], [9, 16], [9, 9], [1, 1]] as [[UInt8]], [["-t", "1"], ["-n", "1"], ["-u"], ["-t", "1", "-J"]])
    func `states out of order`(states: [UInt8], arguments: [String]) throws {
        let listener = try #require(Socket.bound(SOCK_STREAM)), descriptor = listener.descriptor
        #expect(listen(descriptor, 8) == 0)
        let finish = try #require(startThread {
            let control = Socket(owning: accept(descriptor, nil, nil))
            _ = control.receive(37)
            control.send(states)
            shutdown(control.descriptor, SHUT_WR)
            _ = control.receive()
        })
        let result = try Program.run(#require(Programs.swerf), ["-c", "127.0.0.1", "-p", "\(listener.port)"] + arguments)
        finish()
        // (iperf3 takes a test for done when it's told so, whatever came before.)
        #expect(result.exitCode == 1, "\(result.exitCode): \(result.errors.prefix(300))")
        // Why is said where it's looked for.
        #expect(arguments.contains("-J") ? result.output.contains("\"error\"") : result.errors.contains("swerf: error - "))
        withExtendedLifetime(listener) {}
    }
}

/// Datagrams with numbers near 2^63, in two streams, whose sum a report would have to have. (In a process of its own, as above.)
@Suite(.lightNetworkTurns, .ownThreads(timeLimit: .minutes(1)))
struct HostileDatagramTests {
    private static let datagram: [UInt8] = [0, 0, 0, 1, 0, 0, 0, 1, 0x7F] + [UInt8](repeating: 0xFF, count: 7) + [UInt8](repeating: 0, count: 984)
    private static let results: JSONValue = [
        "cpu_util_total": 1, "cpu_util_user": 1, "cpu_util_system": 0, "sender_has_retransmits": -1,
        "streams": .array([1, 3].map { ["id": $0, "bytes": 1000, "retransmits": -1, "jitter": 0, "errors": 0, "packets": 1, "start_time": 0, "end_time": 1] }),
    ]

    private static func message(_ value: JSONValue) -> [UInt8] {
        let text = value.json()
        return (0..<4).map { UInt8(truncatingIfNeeded: text.count >> (24 - 8 * $0)) } + text
    }

    private static func receiveMessage(_ control: Socket) { _ = control.receive(control.receive(4).reduce(0) { $0 << 8 | Int($1) }) }

    @Test(arguments: [[], ["-J"]] as [[String]]) func `to a server`(arguments: [String]) throws {
        let port = try #require(Socket.freePort()), server = try Program(#require(Programs.swerf), ["-s", "-p", "\(port)"] + arguments)
        var connection: Socket?
        while connection == nil { connection = Socket.connected(SOCK_STREAM, to: UInt16(port)) }
        let control = try #require(connection)
        control.send([UInt8](repeating: 0x63, count: 36) + [0])
        #expect(control.receive(1) == [9])
        control.send(Self.message(["udp": true, "omit": 0, "time": 9, "num": 0, "blockcount": 0, "parallel": 2, "len": 1000, "udp_counters_64bit": 1, "client_version": "3.22.2"]))
        #expect(control.receive(1) == [10])
        let streams = try (0..<2).map { _ in
            let stream = try #require(Socket.connected(SOCK_DGRAM, to: UInt16(port)))
            stream.send([0x39, 0x38, 0x37, 0x36])
            #expect(stream.receive(4) == [0x36, 0x37, 0x38, 0x39])
            return stream
        }
        #expect(control.receive(2) == [1, 2])
        for stream in streams { stream.send(Self.datagram) }
        // The end, and the results.
        control.send([4])
        #expect(control.receive(1) == [13])
        control.send(Self.message(Self.results))
        Self.receiveMessage(control)
        #expect(control.receive(1) == [14])
        control.send([16])
        #expect(control.receive().isEmpty)
        server.send(SIGTERM)
        let result = server.finish()
        #expect(result.exitCode == 0, "\(result.exitCode): \(result.errors.prefix(300))")
    }

    /// Two sockets at one port: the first is connected to whoever wrote to it, and the next takes the rest.
    private static func datagramListener(_ port: UInt16) -> Socket? {
        let own = Socket(owning: socket(AF_INET, SOCK_DGRAM, 0))
        SocketOptions.set(own.descriptor, SOL_SOCKET, SO_REUSEADDR, true)
        return SocketAddress.loopback(v6: false, port: port).bind(own.descriptor) ? own : nil
    }

    /// One port for both, had and not only looked for: between a look and a `bind` somebody else can take it.
    private static func listeners() -> (connections: Socket, datagrams: Socket)? {
        for _ in 0..<100 {
            guard let port = Socket.freePort().map(UInt16.init) else { return nil }
            if let connections = Socket.bound(SOCK_STREAM, port: port), let datagrams = datagramListener(port) { return (connections, datagrams) }
        }
        return nil
    }

    @Test(arguments: [[], ["-J"]] as [[String]]) func `to a client`(arguments: [String]) throws {
        let (listener, datagrams) = try #require(Self.listeners()), port = listener.port
        #expect(listen(listener.descriptor, 8) == 0)
        // (As much as is asked for is there with the first datagram.)
        let client = try Program(#require(Programs.swerf), ["-c", "127.0.0.1", "-p", "\(port)", "-u", "-R", "-P", "2", "-l", "1000", "-n", "2000", "--udp-counters-64bit"] + arguments)
        let control = Socket(owning: accept(listener.descriptor, nil, nil))
        _ = control.receive(37)
        control.send([9])
        Self.receiveMessage(control)
        control.send([10])
        var streams: [Socket] = [], next = datagrams
        for _ in 0..<2 {
            var hello: UInt32 = 0, address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let isConnected = withUnsafeMutableBytes(of: &address) { bytes in
                let pointer = bytes.baseAddress!.assumingMemoryBound(to: sockaddr.self)
                return recvfrom(next.descriptor, &hello, 4, 0, pointer, &size) == 4 && connect(next.descriptor, pointer, size) == 0
            }
            try #require(isConnected)
            streams.append(next)
            next = try #require(Self.datagramListener(port))
            streams.last!.send([0x36, 0x37, 0x38, 0x39])
        }
        control.send([1, 2])
        for stream in streams { stream.send(Self.datagram) }
        #expect(control.receive(1) == [4])
        control.send([13])
        Self.receiveMessage(control)
        control.send(Self.message(Self.results) + [14])
        #expect(control.receive(1) == [16])
        shutdown(control.descriptor, SHUT_WR)
        let result = client.finish()
        #expect(result.exitCode == 0, "\(result.exitCode): \(result.errors.prefix(300))")
    }
}
