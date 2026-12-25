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
        #expect(datagram.sender.s_addr == UInt32(0x7F00_0001).bigEndian)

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
        #expect(call.result == UInt8(ascii: "x"))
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
            #expect(call.result == nil)
        }
        #expect(write(writer, "y", 1) == 1)
        var byte: UInt8 = 0
        #expect(read(answered, &byte, 1) == 1 && byte == UInt8(ascii: "y"))
        for descriptor in [reader, writer, answered, answering] { close(descriptor) }
    }
}
