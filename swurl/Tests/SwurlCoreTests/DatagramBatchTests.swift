import Bytes
import BytesTestSupport
import Darwin
import SwurlCore
import Testing

/// Datagrams in batches and one at a time, between two sockets on the loopback interface.
struct DatagramBatchTests {
    /// Two UDP sockets, the first connected to the second.
    private final class Sockets {
        let sender = socket(AF_INET, SOCK_DGRAM, 0), receiver = socket(AF_INET, SOCK_DGRAM, 0)

        init() {
            var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size), room: Int32 = 1 << 20
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    #expect(bind(receiver, address, size) == 0 && getsockname(receiver, address, &size) == 0 && connect(sender, address, size) == 0)
                }
            }
            setsockopt(receiver, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        }

        /// Whether a datagram has come: the loopback interface delivers them on a thread of its own.
        func waitForMore() -> Bool {
            var waiting = pollfd(fd: receiver, events: Int16(POLLIN), revents: 0)
            return poll(&waiting, 1, 10000) == 1
        }

        deinit {
            close(sender)
            close(receiver)
        }
    }

    private static func write(_ datagram: [UInt8], to batch: inout DatagramBatch) {
        let isWritten = batch.append { room in
            room.copyBytes(from: datagram.span.bytes, toByteOffset: 0)
            return datagram.count
        }
        #expect(isWritten)
    }

    private static func takeAll(_ batch: inout DatagramBatch) -> [[UInt8]] {
        var taken: [[UInt8]] = []
        while !batch.isEmpty { batch.takeFirst { taken.append([UInt8](copying: $0.bytes)) } }
        return taken
    }

    /// Every size arrives whole and in order, in batches that grow, whether or not the system has calls for them.
    @Test(arguments: [true, false], [true, false]) func moves(sendsBatches: Bool, receivesBatches: Bool) {
        let sockets = Sockets(), datagrams = (0..<150).map { SampleBytes.random(1 + $0 * 37 % 1452, seed: UInt64($0)) }
        var outgoing = DatagramBatch(capacity: 2, maximumCapacity: 30, slotByteCount: 1452, usesBatches: sendsBatches)
        var incoming = DatagramBatch(capacity: 4, maximumCapacity: 64, slotByteCount: 1452, usesBatches: receivesBatches)
        #expect(incoming.receive(from: sockets.receiver) == -1 && errno == EAGAIN && incoming.isDrained)
        var next = 0, received: [[UInt8]] = []
        while next < datagrams.count {
            while next < datagrams.count, !outgoing.isFull {
                Self.write(datagrams[next], to: &outgoing)
                next += 1
            }
            #expect(outgoing.send(to: sockets.sender) == 0 && outgoing.isEmpty && !outgoing.isFull)
        }
        #expect(outgoing.capacity == 30)
        while received.count < datagrams.count, sockets.waitForMore() {
            let count = incoming.receive(from: sockets.receiver)
            // (With fewer than there was room for, none were left.)
            #expect(count > 0 && incoming.isDrained == (receivesBatches && count < incoming.capacity))
            received += Self.takeAll(&incoming)
        }
        #expect(received == datagrams)
        #expect(receivesBatches || incoming.capacity == 4)
    }

    /// One that's too large for the interface is dropped, by itself.
    @Test(arguments: [true, false]) func tooLarge(usesBatches: Bool) {
        let sockets = Sockets(), small = SampleBytes.random(100), last = SampleBytes.random(200)
        var outgoing = DatagramBatch(capacity: 4, maximumCapacity: 4, slotByteCount: 65535, usesBatches: usesBatches)
        for datagram in [small, SampleBytes.random(65530), last] { Self.write(datagram, to: &outgoing) }
        #expect(outgoing.send(to: sockets.sender) == EMSGSIZE)
        outgoing.removeFirst()
        #expect(outgoing.send(to: sockets.sender) == 0)
        var incoming = DatagramBatch(capacity: 4, maximumCapacity: 4, slotByteCount: 1452), received: [[UInt8]] = []
        while received.count < 2, sockets.waitForMore(), incoming.receive(from: sockets.receiver) > 0 { received += Self.takeAll(&incoming) }
        #expect(received == [small, last])
    }

    /// A port nobody listens on says so.
    @Test func refused() {
        let sockets = Sockets(), gone = Sockets()
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                #expect(getsockname(gone.receiver, address, &size) == 0 && connect(sockets.sender, address, size) == 0)
            }
        }
        // (The receiver's port is free once it's closed, and stays so: the system hands out others first.)
        shutdown(gone.receiver, SHUT_RDWR)
        dup2(gone.sender, gone.receiver)
        var batch = DatagramBatch(capacity: 2, maximumCapacity: 2, slotByteCount: 1452)
        Self.write([1], to: &batch)
        _ = batch.send(to: sockets.sender)
        var waiting = pollfd(fd: sockets.sender, events: Int16(POLLIN), revents: 0)
        #expect(poll(&waiting, 1, 5000) == 1)
        #expect(batch.receive(from: sockets.sender) == -1 && errno == ECONNREFUSED)
    }
}
