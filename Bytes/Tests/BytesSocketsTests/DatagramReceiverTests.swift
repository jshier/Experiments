import Bytes
import BytesSockets
import BytesTesting
import Darwin
import Testing

@Suite(.timeLimit(.minutes(1)))
struct DatagramReceiverTests {
    /// Two UDP sockets on loopback, one connected to the other.
    private static func pair() -> (receiver: Int32, sender: Int32) {
        let receiver = socket(AF_INET, SOCK_DGRAM, 0), sender = socket(AF_INET, SOCK_DGRAM, 0)
        SocketAddress.loopback(v6: false, port: 0).withAddress { _ = bind(receiver, $0, $1) }
        SocketAddress.loopback(v6: false, port: UInt16(SocketAddress.described(receiver, peer: false).port)).withAddress { _ = connect(sender, $0, $1) }
        return (receiver, sender)
    }

    @Test func `a datagram, its sender, its time, and its class`() {
        let (receiver, sender) = Self.pair()
        defer {
            close(receiver)
            close(sender)
        }
        var datagram = DatagramReceiver(byteCount: 8)
        #expect(datagram.receive(from: receiver) == EAGAIN)
        #expect(datagram.arrival == 0 && datagram.trafficClass == nil)
        // Nothing was asked for yet.
        #expect(send(sender, "first", 5, 0) == 5)
        #expect(waitUntilReady(receiver, for: Int16(POLLIN), .none) != 0)
        #expect(datagram.receive(from: receiver) == 0)
        #expect(datagram.bytes.byteCount == 5 && datagram.arrival == 0 && datagram.trafficClass == nil)
        #expect(datagram.sender == SocketAddress(of: sender))
        #expect(datagram.sender.internetAddress == IPAddress(ipv4: 0x7F00_0001) && datagram.sender.scope == 0)

        var isOn: Int32 = 1
        #expect(DatagramBatch.enableArrivalTimes(receiver))
        #expect(setsockopt(receiver, SOL_SOCKET, DatagramReceiver.SystemOption.receivesTrafficClass, &isOn, 4) == 0)
        let before = mach_absolute_time()
        // Longer than there's room for.
        #expect(send(sender, "0123456789", 10, 0) == 10)
        #expect(waitUntilReady(receiver, for: Int16(POLLIN), .none) != 0)
        #expect(datagram.receive(from: receiver) == 0)
        #expect(datagram.arrival >= before && datagram.arrival <= mach_absolute_time())
        #expect(datagram.trafficClass != nil)
        #expect(datagram.bytes.byteCount == 8 && datagram.bytes.unsafeLoad(fromByteOffset: 7, as: UInt8.self) == UInt8(ascii: "7"))
        #expect(datagram.receive(from: receiver) == EAGAIN)
        #expect(datagram.bytes.byteCount == 0 && datagram.arrival == 0)
        // (Nobody has sent what isn't there.)
        #expect(datagram.sender.internetAddress == nil)
    }

    /// Its sender's interface, and what only its header said.
    @Test(arguments: ["::1", "fe80::1%lo0"]) func `a datagram over IPv6`(_ host: String) throws {
        let receiver = socket(AF_INET6, SOCK_DGRAM, 0), sender = socket(AF_INET6, SOCK_DGRAM, 0)
        defer {
            close(receiver)
            close(sender)
        }
        let address = try #require(SocketAddress(numeric: Array(host.utf8), port: 0))
        #expect(address.bind(receiver))
        let bound = try #require(SocketAddress(of: receiver))
        #expect(bound.connect(sender))
        #expect(SocketAddress(of: sender, peer: true) == bound && SocketAddress(of: receiver, peer: true) == nil)

        var datagram = DatagramReceiver(byteCount: 100)
        #expect(send(sender, "first", 5, 0) == 5)
        #expect(waitUntilReady(receiver, for: Int16(POLLIN), .none) != 0)
        #expect(datagram.receive(from: receiver) == 0)
        #expect(datagram.bytes.byteCount == 5 && datagram.hopLimit == nil && datagram.headerTrafficClass == nil)
        #expect(datagram.sender == SocketAddress(of: sender) && datagram.sender.internetAddress == address.internetAddress)
        #expect(datagram.sender.scope == address.scope && NetworkInterfaces.name(of: datagram.sender.scope) == (host == "::1" ? nil : "lo0"))

        #expect(DatagramBatch.enableArrivalTimes(receiver))
        #expect(SocketOptions.set(receiver, IPPROTO_IPV6, DatagramReceiver.SystemOption.receivesHopLimit, true) && SocketOptions.set(receiver, IPPROTO_IPV6, IPV6_RECVTCLASS, true))
        #expect(SocketOptions.set(sender, IPPROTO_IPV6, IPV6_UNICAST_HOPS, 7) && SocketOptions.setTrafficClass(sender, AF_INET6, 184))
        #expect(send(sender, "second", 6, 0) == 6)
        #expect(waitUntilReady(receiver, for: Int16(POLLIN), .none) != 0)
        #expect(datagram.receive(from: receiver) == 0)
        #expect(datagram.bytes.byteCount == 6 && datagram.hopLimit == 7 && datagram.headerTrafficClass == 184 && datagram.arrival > 0)
        #expect(datagram.receive(from: receiver) == EAGAIN)
        #expect(datagram.hopLimit == nil && datagram.headerTrafficClass == nil)
    }

    @Test func `a call that takes its time`() throws {
        var ends: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0)
        let (reader, writer) = (ends[0], ends[1])
        let call = try #require(BlockingCall {
            var byte: UInt8 = 0
            defer { close(reader) }
            return read(reader, &byte, 1) == 1 ? byte : 0
        })
        #expect(waitUntilReady(call.descriptor, for: Int16(POLLIN), Deadline(time: 0)) == 0)
        #expect(write(writer, "x", 1) == 1)
        #expect(waitUntilReady(call.descriptor, for: Int16(POLLIN), .none) != 0)
        // (Once: it's handed over.)
        #expect(call.takeResult() == UInt8(ascii: "x") && call.takeResult() == nil)
        close(writer)
    }

    /// Its thread goes on, and needs nothing of whoever began it.
    @Test func `a call that nobody waits for`() throws {
        var ends: [Int32] = [-1, -1], answer: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0 && pipe(&answer) == 0)
        let (reader, writer, answered, answering) = (ends[0], ends[1], answer[0], answer[1])
        do {
            let call = try #require(BlockingCall {
                var byte: UInt8 = 0
                _ = read(reader, &byte, 1)
                _ = write(answering, &byte, 1)
                return [byte]
            })
            #expect(call.takeResult() == nil)
        }
        #expect(write(writer, "y", 1) == 1)
        var byte: UInt8 = 0
        #expect(read(answered, &byte, 1) == 1 && byte == UInt8(ascii: "y"))
        for descriptor in [reader, writer, answered, answering] { close(descriptor) }
    }
}
