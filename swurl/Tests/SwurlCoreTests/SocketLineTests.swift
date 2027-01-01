import Bytes
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import SwurlCore
import Synchronization
import Testing

/// What a socket in common gives to whom, without connections: the test is the server.
@Suite struct SocketLineTests {
    /// A server's socket, and one that's shared, connected to it.
    private final class Bench {
        let server: Int32, port: UInt16, shared: SharedSocket, time = Atomic(UInt64(0))
        private var isOpen = true

        init(isConnected: Bool = true) throws {
            server = try #require(Descriptors.openSocket(AF_INET, SOCK_DGRAM))
            #expect(SocketAddress.loopback(v6: false, port: 0).bind(server))
            port = UInt16(SocketAddress.described(server, peer: false).port)
            let own = try #require(Descriptors.openSocket(AF_INET, SOCK_DGRAM))
            #expect(isConnected ? SocketAddress.loopback(v6: false, port: port).connect(own) : SocketAddress.loopback(v6: false, port: 0).bind(own))
            shared = SharedSocket(descriptor: own, isConnected: isConnected, slotByteCount: 2048, time: { 0 })
        }

        var address: SocketAddress { .loopback(v6: false, port: port) }

        /// Sends a packet to a connection, or, without one, to nobody.
        func say(_ text: String, to id: UInt64?, from other: Int32? = nil) {
            var datagram: [UInt8] = [0x40]
            for shift in 0..<8 { datagram.append(UInt8(truncatingIfNeeded: (id ?? 0) >> (8 * shift))) }
            var batch = DatagramBatch(capacity: 1, maximumCapacity: 1, slotByteCount: 2048)
            _ = batch.append { room in
                room.copyBytes(from: (datagram + Array(text.utf8)).span.bytes, toByteOffset: 0)
                return datagram.count + text.utf8.count
            }
            #expect(batch.send(to: other ?? server, at: .loopback(v6: false, port: UInt16(SocketAddress.described(shared.descriptor, peer: false).port))) == 0)
        }

        func stop() {
            if isOpen { close(server) }
            isOpen = false
        }

        deinit { stop() }
    }

    private static func words(_ buffer: inout ByteBuffer) -> [String] {
        var words: [String] = []
        while !buffer.isEmpty {
            let count = Int(buffer.unread.load(fromByteOffset: 0, as: UInt32.self))
            words.append(String(decoding: [UInt8](copying: buffer.unread.extracting(13..<4 + count)), as: UTF8.self))
            buffer.consume(4 + count)
        }
        return words
    }

    /// Waits as a thread does until there's something, and takes it: nothing and no error if it takes too long.
    private static func hear(_ line: SocketLine, within milliseconds: Int32 = 20_000) -> (words: [String], error: Int32) {
        while true {
            var buffer = ByteBuffer(capacity: 0)
            let (count, error, _) = line.take(&buffer)
            if count > 0 || error != 0 { return (words(&buffer), error) }
            guard let own = line.beginWaiting() else { continue }
            var entries = [own.socket, own.bell]
            let ready = poll(&entries, 2, milliseconds)
            line.endWaiting()
            if ready == 0 { return ([], 0) }
        }
    }

    /// Sends until the system says that nobody's there, to `line` or to whoever reads for all.
    ///
    /// Never one datagram after another without a pause: a flood of them has the kernel drop what others send on loopback (its queue holds 256 packets), and it says only every 100 ms that a port is closed.
    private static func findRefusal(_ line: SocketLine) throws {
        var batch = DatagramBatch(capacity: 1, maximumCapacity: 1, slotByteCount: 16)
        let trips = try LoopbackTrips()
        while true {
            _ = batch.append { _ in 1 }
            if line.send(&batch) != 0 { return }
            // Loopback keeps the order: the first comes after the datagram, and the second after the answer to it.
            for _ in 0..<2 { trips.make() }
            guard line.beginWaiting() != nil else { return }
            line.endWaiting()
        }
    }

    /// An error that came with a datagram that nobody had taken yet is told by itself.
    @Test(.timeLimit(.minutes(1))) func errorBehindDatagram() throws {
        let bench = try Bench(), one = try #require(bench.shared.join(to: nil)), other = try #require(bench.shared.join(to: nil))
        let told = Tellings()
        #expect(one.wait { told.signal() })
        bench.say("last", to: one.id)
        told.wait()
        bench.stop()
        try Self.findRefusal(other)
        // (That may have been told, too, before anybody looked.)
        while told.takeIfThere() {}
        var buffer = ByteBuffer(capacity: 0)
        let first = one.take(&buffer)
        #expect(first.count == 1 && first.error == 0 && !first.isDrained && Self.words(&buffer) == ["last"])
        told.wait()
        #expect(one.take(&buffer).error == ECONNREFUSED)
        for line in [one, other] { line.leave(hasGoneSilent: false) }
        #expect(bench.shared.join(to: nil) == nil)
    }

    /// Another's send finds out that the server has gone, before anybody has read its last word.
    @Test(.timeLimit(.minutes(1))) func lastWord() throws {
        for _ in 0..<20 {
            let bench = try Bench(), one = try #require(bench.shared.join(to: nil)), other = try #require(bench.shared.join(to: nil))
            bench.say("bye", to: one.id)
            bench.stop()
            try Self.findRefusal(other)
            let heard = Self.hear(one)
            #expect(heard.words == ["bye"] && Self.hear(one).error == ECONNREFUSED && Self.hear(other).error == ECONNREFUSED)
            for line in [one, other] { line.leave(hasGoneSilent: false) }
        }
    }

    /// The same where nobody but the sender can find out, since nobody reads the socket.
    @Test(.timeLimit(.minutes(1))) func lastWordAlone() throws {
        for _ in 0..<20 {
            let bench = try Bench(), line = try #require(bench.shared.join(to: nil))
            bench.say("bye", to: line.id)
            bench.stop()
            try Self.findRefusal(line)
            #expect(Self.hear(line).words == ["bye"] && Self.hear(line).error == ECONNREFUSED)
            line.leave(hasGoneSilent: false)
        }
    }

    /// The system's error comes right after a datagram, and nobody sends anything more: all hear of it nonetheless.
    @Test(.timeLimit(.minutes(1))) func errorAfterDatagram() throws {
        var rounds = 0
        // Some are lost: the system says every 100 ms at most that a port is closed, whoever asked, and other tests ask too.
        for _ in 0..<100 where rounds < 20 {
            let bench = try Bench(), lines = try (0..<2).map { _ in try #require(bench.shared.join(to: nil)) }
            bench.say("bye", to: lines[0].id)
            bench.stop()
            var byte: UInt8 = 0
            _ = send(bench.shared.descriptor, &byte, 1, 0)
            #expect(Self.hear(lines[0]).words == ["bye"])
            let error = Self.hear(lines[0], within: 250).error
            if error != 0 {
                #expect(error == ECONNREFUSED && Self.hear(lines[1]).error == ECONNREFUSED)
                rounds += 1
            }
            for line in lines { line.leave(hasGoneSilent: false) }
        }
        #expect(rounds == 20)
    }

    /// Each gets its own, from its own server.
    @Test(.timeLimit(.minutes(1))) func strangers() throws {
        let bench = try Bench(isConnected: false), stranger = try Bench()
        let one = try #require(bench.shared.join(to: bench.address)), other = try #require(bench.shared.join(to: stranger.address))
        bench.say("nobody's", to: nil)
        bench.say("guessed", to: one.id, from: stranger.server)
        bench.say("right", to: one.id)
        bench.say("theirs", to: other.id, from: stranger.server)
        #expect(Self.hear(one).words == ["right"] && Self.hear(other).words == ["theirs"])
        // Alone again, it reads for itself.
        other.leave(hasGoneSilent: false)
        bench.say("still", to: one.id)
        #expect(Self.hear(one).words == ["still"])
        one.leave(hasGoneSilent: false)
    }

    /// Whoever is cancelled hears of that, and nothing else.
    @Test(.timeLimit(.minutes(1))) func cancelled() throws {
        let bench = try Bench(), one = try #require(bench.shared.join(to: nil)), other = try #require(bench.shared.join(to: nil))
        bench.say("late", to: one.id)
        bench.say("for you", to: other.id)
        #expect(Self.hear(other).words == ["for you"])
        one.cancel()
        let heard = Self.hear(one)
        #expect(heard.words.isEmpty && heard.error == ECONNABORTED)
        bench.say("more", to: other.id)
        #expect(Self.hear(other).words == ["more"])
        for line in [one, other] { line.leave(hasGoneSilent: false) }
    }

    /// A socket on which nobody hears anything isn't the next one's; if others do, it's their server's fault.
    @Test(.timeLimit(.minutes(1))) func silence() throws {
        let bench = try Bench(), one = try #require(bench.shared.join(to: nil)), silent = try #require(bench.shared.join(to: nil))
        bench.say("hello", to: one.id)
        #expect(Self.hear(one).words == ["hello"])
        silent.leave(hasGoneSilent: true)
        let next = try #require(bench.shared.join(to: nil))
        next.leave(hasGoneSilent: true)
        #expect(bench.shared.join(to: nil) == nil)
        bench.say("still here", to: one.id)
        #expect(Self.hear(one).words == ["still here"])
        one.leave(hasGoneSilent: false)
    }

    /// The same for one that's only in doubt, and stays.
    @Test(.timeLimit(.minutes(1))) func doubt() throws {
        let bench = try Bench(), one = try #require(bench.shared.join(to: nil)), silent = try #require(bench.shared.join(to: nil))
        bench.say("hello", to: one.id)
        #expect(Self.hear(one).words == ["hello"])
        silent.doubt()
        let next = try #require(bench.shared.join(to: nil))
        next.doubt()
        #expect(bench.shared.join(to: nil) == nil)
        bench.say("after all", to: silent.id)
        #expect(Self.hear(silent).words == ["after all"])
        for line in [one, silent, next] { line.leave(hasGoneSilent: false) }
    }
}

/// A socket that sends to itself: when a datagram has come back, what was sent on loopback before it has arrived.
private final class LoopbackTrips {
    private let descriptor: Int32

    init() throws {
        descriptor = try #require(Descriptors.openSocket(AF_INET, SOCK_DGRAM))
        #expect(SocketAddress.loopback(v6: false, port: 0).bind(descriptor))
        #expect(SocketAddress.loopback(v6: false, port: UInt16(SocketAddress.described(descriptor, peer: false).port)).connect(descriptor))
    }

    deinit { close(descriptor) }

    func make() {
        var byte: UInt8 = 0
        #expect(send(descriptor, &byte, 1, 0) == 1)
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        poll(&entry, 1, -1)
        #expect(recv(descriptor, &byte, 1, 0) == 1)
    }
}

/// Counts what's told, for a thread that waits for it.
private final class Tellings: Sendable {
    private let count = Mutex(0), signalled = Signal()

    func signal() {
        count.withLock { $0 += 1 }
        signalled.broadcast()
    }

    func takeIfThere() -> Bool {
        count.withLock { count in
            defer { count = max(0, count - 1) }
            return count > 0
        }
    }

    func wait() { signalled.wait { takeIfThere() } }
}
