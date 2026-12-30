import Bytes
import BytesSockets
import BytesTestSupport
import Darwin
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

    /// One socket that's connected to nobody, and several others: each datagram gets to whom it's for, and says who sent it.
    @Test(arguments: [true, false], [true, false]) func names(isV6: Bool, usesBatches: Bool) throws {
        func made() throws -> (descriptor: Int32, address: SocketAddress) {
            let descriptor = try #require(Descriptors.openSocket(isV6 ? AF_INET6 : AF_INET, SOCK_DGRAM))
            #expect(SocketAddress.loopback(v6: isV6, port: 0).bind(descriptor))
            return (descriptor, .loopback(v6: isV6, port: UInt16(SocketAddress.described(descriptor, peer: false).port)))
        }
        func wait(_ descriptor: Int32) {
            var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            #expect(poll(&entry, 1, 10000) == 1)
        }
        let hub = try made(), others = try (0..<3).map { _ in try made() }
        defer { for each in others + [hub] { close(each.descriptor) } }
        var outgoing = DatagramBatch(capacity: 3, maximumCapacity: 6, slotByteCount: 100, usesBatches: usesBatches)
        var incoming = DatagramBatch(capacity: 3, maximumCapacity: 6, slotByteCount: 100, telling: .source, usesBatches: usesBatches)
        for round in 0..<3 as Range<UInt8> {
            for (index, other) in others.enumerated() {
                for datagram in 0..<3 as Range<UInt8> { Self.write([round, UInt8(index), datagram], to: &outgoing) }
                #expect(outgoing.send(to: hub.descriptor, at: other.address) == 0 && outgoing.isEmpty)
                // Back from there, to an address that's named just once.
                var heard = 0
                while heard < 3 {
                    wait(other.descriptor)
                    let count = incoming.receive(from: other.descriptor)
                    #expect(count > 0)
                    incoming.takeAllNamed { datagram, source in
                        let isHubs = hub.address.isNamed(source), isOwn = other.address.isNamed(source)
                        let isOtherFamilys = SocketAddress.loopback(v6: !isV6, port: hub.address.port).isNamed(source)
                        #expect([UInt8](copying: datagram) == [round, UInt8(index), UInt8(heard)] && isHubs && !isOwn && !isOtherFamilys)
                        heard += 1
                    }
                }
                Self.write([UInt8(index)], to: &outgoing)
                #expect(outgoing.send(to: other.descriptor, at: hub.address) == 0)
            }
            var seen: Set<Int> = []
            while seen.count < others.count {
                wait(hub.descriptor)
                #expect(incoming.receive(from: hub.descriptor) > 0)
                incoming.takeAllNamed { datagram, source in
                    var senders: [Int] = []
                    for index in others.indices where others[index].address.isNamed(source) { senders.append(index) }
                    #expect(senders == [Int(datagram.byte(at: 0))])
                    seen.insert(Int(datagram.byte(at: 0)))
                }
            }
        }
        // Without a name, a socket that isn't connected sends nothing, though it did a moment ago.
        Self.write([1], to: &outgoing)
        Self.write([2], to: &outgoing)
        #expect(outgoing.send(to: hub.descriptor) == EDESTADDRREQ && outgoing.count == 2)
        let isNobodys = hub.address.isNamed(RawSpan())
        #expect(!isNobodys)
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

    /// With arrival times: in order, on this clock, and none without them.
    @Test func arrivalTimes() {
        let sockets = Sockets(), ticks = MachTicks(), start = now()
        #expect(DatagramBatch.enableArrivalTimes(sockets.receiver))
        var outgoing = DatagramBatch(capacity: 20, maximumCapacity: 20, slotByteCount: 100)
        outgoing.fillSlots { room in room.storeBytes(of: 0x55, toByteOffset: 99, as: UInt8.self) }
        for index in 0..<20 {
            let isWritten = outgoing.append { room in
                room.storeBytes(of: UInt8(index), toByteOffset: 0, as: UInt8.self)
                return 100
            }
            #expect(isWritten)
        }
        #expect(outgoing.send(to: sockets.sender) == 0)
        var incoming = DatagramBatch(capacity: 2, maximumCapacity: 8, slotByteCount: 100, telling: .time), last = start, next: UInt8 = 0
        while next < 20, sockets.waitForMore(), incoming.receive(from: sockets.receiver) > 0 {
            incoming.takeAll { datagram, arrival in
                let time = ticks.nanoseconds(arrival)
                #expect(datagram.byteCount == 100 && datagram.byte(at: 0) == next && datagram.byte(at: 99) == 0x55 && time >= last && time <= now())
                (next, last) = (next + 1, time)
            }
            let isEmpty = incoming.isEmpty
            #expect(isEmpty)
        }
        #expect(next == 20)
    }

    /// A socket that doesn't say when: 0, whatever the slots had before; and one datagram at a time, a socket that does.
    @Test(arguments: [true, false]) func `no arrival times`(usesBatches: Bool) {
        let with = Sockets(), without = Sockets()
        #expect(DatagramBatch.enableArrivalTimes(with.receiver))
        var incoming = DatagramBatch(capacity: 4, maximumCapacity: 4, slotByteCount: 100, telling: .time, usesBatches: usesBatches)
        for (sockets, hasTimes) in [(with, usesBatches), (without, false), (with, usesBatches)] {
            var outgoing = DatagramBatch(capacity: 3, maximumCapacity: 3, slotByteCount: 100), seen = 0
            for size in [1, 50, 100] { Self.write(SampleBytes.random(size, seed: UInt64(size)), to: &outgoing) }
            #expect(outgoing.send(to: sockets.sender) == 0)
            while seen < 3, sockets.waitForMore(), incoming.receive(from: sockets.receiver) > 0 {
                incoming.takeAll { datagram, arrival in
                    #expect(datagram.byteCount == [1, 50, 100][seen] && (arrival != 0) == hasTimes)
                    seen += 1
                }
            }
            #expect(seen == 3)
        }
    }

    /// Slots filled once keep their payload through any number of batches, whatever is written at their start.
    @Test func `slots keep what they have`() {
        let sockets = Sockets(), payload = SampleBytes.random(400, seed: 8)
        var outgoing = DatagramBatch(capacity: 5, maximumCapacity: 5, slotByteCount: 400)
        outgoing.fillSlots { room in room.copyBytes(from: payload.span.bytes, toByteOffset: 0) }
        var incoming = DatagramBatch(capacity: 5, maximumCapacity: 5, slotByteCount: 400), next = 0
        for round in 0..<4 {
            for index in 0..<5 {
                let isWritten = outgoing.append { room in
                    room.storeBytes(of: UInt8(round * 5 + index), toByteOffset: 0, as: UInt8.self)
                    return 400 - index
                }
                #expect(isWritten)
            }
            let isFull = outgoing.isFull, count = outgoing.count
            #expect(isFull && count == 5)
            #expect(outgoing.send(to: sockets.sender) == 0)
            while next < round * 5 + 5, sockets.waitForMore(), incoming.receive(from: sockets.receiver) > 0 {
                for datagram in Self.takeAll(&incoming) {
                    #expect(datagram == [UInt8(next)] + payload[1..<(400 - next % 5)])
                    next += 1
                }
            }
        }
        #expect(next == 20)
    }

    /// Forgotten datagrams aren't sent, and nothing written is no datagram.
    @Test func `forgotten datagrams`() {
        let sockets = Sockets()
        var outgoing = DatagramBatch(capacity: 4, maximumCapacity: 4, slotByteCount: 10)
        for byte in 1...3 as ClosedRange<UInt8> { Self.write([byte], to: &outgoing) }
        outgoing.removeAll()
        let isWritten = outgoing.append { _ in 0 }, isEmpty = outgoing.isEmpty
        #expect(!isWritten && isEmpty)
        Self.write([4], to: &outgoing)
        #expect(outgoing.send(to: sockets.sender) == 0)
        var incoming = DatagramBatch(capacity: 4, maximumCapacity: 4, slotByteCount: 10)
        #expect(sockets.waitForMore() && incoming.receive(from: sockets.receiver) == 1)
        #expect(Self.takeAll(&incoming) == [[4]])
    }

    /// Two batches with one memory between them: each takes it when it has something to do, and gives it back when that's done. Sizes, times, and headers are the
    /// batch's own again each time, whatever the other left there.
    @Test(arguments: [true, false]) func `memory lent`(usesBatches: Bool) {
        let sockets = Sockets(), datagrams = (0..<60).map { SampleBytes.random(1 + $0 * 131 % 1452, seed: UInt64($0)) }
        #expect(DatagramBatch.enableArrivalTimes(sockets.receiver))
        var spares = SpareBuffers(), sent = 0, received: [[UInt8]] = []
        var outgoing = DatagramBatch(capacity: 2, maximumCapacity: 8, slotByteCount: 1452, usesBatches: usesBatches)
        var incoming = DatagramBatch(capacity: 2, maximumCapacity: 8, slotByteCount: 1452, telling: .time, usesBatches: usesBatches)
        let areGiven = outgoing.giveMemory(to: &spares) && incoming.giveMemory(to: &spares)
        #expect(areGiven && !outgoing.hasMemory && !incoming.hasMemory && spares.count == 2)
        while sent < datagrams.count {
            outgoing.takeMemory(from: &spares)
            let first = sent
            while sent < datagrams.count, !outgoing.isFull {
                Self.write(datagrams[sent], to: &outgoing)
                sent += 1
            }
            // With datagrams in it, it's not to be had.
            let isGivenFull = outgoing.giveMemory(to: &spares)
            #expect(!isGivenFull && outgoing.count == sent - first)
            #expect(outgoing.send(to: sockets.sender) == 0)
            errno = 77
            let isGiven = outgoing.giveMemory(to: &spares)
            #expect(isGiven && errno == 77)
            incoming.takeMemory(from: &spares)
            while received.count < sent, sockets.waitForMore(), incoming.receive(from: sockets.receiver) > 0 {
                incoming.takeAll { datagram, arrival in
                    received.append([UInt8](copying: datagram))
                    #expect((arrival != 0) == usesBatches)
                }
            }
            incoming.giveMemory(to: &spares)
        }
        #expect(received == datagrams && outgoing.capacity == 8)
    }

    /// Without memory, and nobody's to take, whatever needs room makes some.
    @Test func `memory of its own`() {
        let sockets = Sockets()
        var spares = SpareBuffers(maximumByteCount: 0)
        var outgoing = DatagramBatch(capacity: 2, maximumCapacity: 2, slotByteCount: 100), incoming = DatagramBatch(capacity: 2, maximumCapacity: 2, slotByteCount: 100)
        for round in 0..<3 as Range<UInt8> {
            outgoing.giveMemory(to: &spares)
            incoming.giveMemory(to: &spares)
            let isFull = outgoing.isFull, isEmpty = outgoing.isEmpty
            #expect(!isFull && isEmpty && spares.count == 0)
            #expect(outgoing.send(to: sockets.sender) == 0) // Nothing.
            if round == 1 { outgoing.fillSlots { room in room.storeBytes(of: 9, toByteOffset: 1, as: UInt8.self) } }
            Self.write([round], to: &outgoing)
            #expect(outgoing.send(to: sockets.sender) == 0)
            #expect(sockets.waitForMore() && incoming.receive(from: sockets.receiver) == 1)
            #expect(Self.takeAll(&incoming) == [[round]])
        }
    }

    /// Emptied from the front, with more slots than it has after giving them back: the next datagram goes into the first.
    @Test(arguments: [true, false]) func `fewer slots than were taken`(isLent: Bool) {
        let sockets = Sockets()
        var outgoing = DatagramBatch(capacity: 8, maximumCapacity: 8, slotByteCount: 100), incoming = DatagramBatch(capacity: 1, maximumCapacity: 4, slotByteCount: 100)
        var spares = SpareBuffers(maximumByteCount: 0)
        // (One slot at first: one datagram fills it, and it grows, however few have come when it looks.)
        for round in 0..<2 {
            for index in 0..<8 as Range<UInt8> { Self.write([index], to: &outgoing) }
            #expect(outgoing.send(to: sockets.sender) == 0)
            outgoing.removeAll()
            var count = 0
            while count < 8, sockets.waitForMore() {
                let taken = incoming.receive(from: sockets.receiver)
                guard taken > 0 else { break }
                count += taken
                if round == 0 { incoming.removeAll() } else { while !incoming.isEmpty { incoming.takeFirst { _ in } } }
            }
            #expect(count == 8 && incoming.capacity == 4)
        }
        if isLent { incoming.giveMemory(to: &spares) } else { incoming.releaseMemory() }
        let capacity = incoming.capacity
        #expect(capacity == (isLent ? 4 : 1))
        for index in 0..<capacity {
            let isFull = incoming.isFull
            #expect(!isFull)
            Self.write([UInt8(index)], to: &incoming)
        }
        let isFull = incoming.isFull, count = incoming.count
        #expect(isFull && count == capacity)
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
        // (Again if there's no answer: the system limits how many such a second has, for all programs, and may give the port to somebody else.)
        for _ in 0..<20 {
            let sockets = Sockets(), gone = Sockets()
            var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    #expect(getsockname(gone.receiver, address, &size) == 0 && connect(sockets.sender, address, size) == 0)
                }
            }
            // The receiver's port is free once it's closed.
            shutdown(gone.receiver, SHUT_RDWR)
            dup2(gone.sender, gone.receiver)
            var batch = DatagramBatch(capacity: 2, maximumCapacity: 2, slotByteCount: 1452)
            Self.write([1], to: &batch)
            _ = batch.send(to: sockets.sender)
            var waiting = pollfd(fd: sockets.sender, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 500) == 1 else { continue }
            #expect(batch.receive(from: sockets.sender) == -1 && errno == ECONNREFUSED)
            return
        }
        Issue.record("never refused")
    }
}
