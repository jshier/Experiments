import Bytes
import BytesSockets
import BytesTesting
import Darwin
import Synchronization
import Testing

struct ThreadTests {
    @Test func `a joined thread has run`() {
        let count = Atomic(0)
        guard let thread = JoinableThread(quality: QOS_CLASS_USER_INITIATED, stackByteCount: 256 << 10, { count.add(1, ordering: .relaxed) }) else {
            Issue.record("no thread")
            return
        }
        thread.join()
        #expect(count.load(ordering: .relaxed) == 1)
    }

    @Test func `a thread is of the quality it was asked for`() {
        let quality = Atomic<UInt32>(0)
        guard let thread = JoinableThread(quality: QOS_CLASS_UTILITY, { quality.store(qos_class_self().rawValue, ordering: .relaxed) }) else {
            Issue.record("no thread")
            return
        }
        thread.join()
        #expect(quality.load(ordering: .relaxed) == QOS_CLASS_UTILITY.rawValue)
    }

    @Test(.timeLimit(.minutes(1))) func `a detached thread wakes a queue`() {
        guard var queue = EventQueue() else {
            Issue.record("no descriptor left")
            return
        }
        let waker = queue.waker
        #expect(startDetachedThread { waker.wake() })
        #expect(queue.wait(until: .none) == 1)
        #expect(queue.event(at: 0) == .woken)
    }
}

struct NameLookupTests {
    @Test func `numeric addresses are read without asking`() throws {
        let found = try NameLookup.addresses(of: Array("::1".utf8), port: 80, isNumeric: true)
        #expect(found.count == 1 && found[0].isLoopback && found[0].family == AF_INET6 && found[0].port == 80)
        #expect(throws: NameLookup.Failure.self) { _ = try NameLookup.addresses(of: Array("localhost".utf8), port: 80, isNumeric: true) }
    }

    /// Why there's nothing, with a thread and without.
    @Test func `names without addresses`() {
        for (name, isNumeric) in [("no.such.name.invalid", false), ("localhost", true)] {
            for deadline in [Deadline.none, Deadline(after: 60_000_000_000, from: now())] {
                do {
                    _ = try NameLookup.addresses(of: Array(name.utf8), port: 1, family: AF_INET6, isNumeric: isNumeric, deadline: deadline)
                    Issue.record("found \(name)")
                } catch {
                    guard case let .notFound(reason) = error else {
                        Issue.record("\(error)")
                        continue
                    }
                    #expect(reason != 0 && !NameLookup.message(for: reason).isEmpty)
                }
            }
        }
    }

    @Test func `localhost, by a family, with and without a deadline`() throws {
        for deadline in [Deadline.none, Deadline(after: 60_000_000_000, from: now())] {
            let found = try NameLookup.addresses(of: Array("localhost".utf8), port: 7, family: AF_INET, deadline: deadline)
            #expect(found.first?.bytes == [127, 0, 0, 1])
        }
    }

    @Test func `no name is any address`() throws {
        #expect(try NameLookup.addresses(of: [], port: 5201, family: AF_INET).first?.bytes == [0, 0, 0, 0])
    }

    @Test func `a passed deadline`() {
        #expect(throws: NameLookup.Failure.self) { _ = try NameLookup.addresses(of: Array("localhost".utf8), port: 7, deadline: Deadline(time: 1)) }
    }

    @Test func messages() { #expect(NameLookup.message(for: EAI_NONAME) == String(cString: gai_strerror(EAI_NONAME))) }
}

struct SocketAddressTests {
    @Test func `scoped and padded addresses take the system`() {
        #expect(SocketAddress(numeric: Array("fe80::1%lo0".utf8), port: 1)?.isLinkLocal == true)
        #expect(SocketAddress(numeric: Array("127.000.000.001".utf8), port: 1)?.isLoopback == true)
        #expect(SocketAddress(numeric: Array("example.com".utf8), port: 1) == nil)
    }

    @Test func `families, ports, and bytes`() throws {
        let four = try #require(SocketAddress(numeric: Array("192.0.2.7".utf8), port: 80)), six = try #require(SocketAddress(numeric: Array("2001:db8::7".utf8), port: 443))
        #expect(four.family == AF_INET && four.port == 80 && four.bytes == [192, 0, 2, 7] && four.byteCount == 16 && !four.isLoopback && !four.isLinkLocal)
        #expect(six.family == AF_INET6 && six.port == 443 && six.bytes == [0x20, 1, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [7] && six.byteCount == 28 && !six.isLoopback)
        // The port is no part of what a machine is.
        var other = four
        other.setPort(0xABCD)
        #expect(other.port == 0xABCD && four.port == 80 && other.isSame(as: four) && !four.isSame(as: six))
        #expect(try #require(SocketAddress(bytes: six.bytes, port: 1)).isSame(as: six) && SocketAddress(bytes: [1, 2, 3], port: 1) == nil)
        for isV6 in [false, true] { #expect(SocketAddress.loopback(v6: isV6, port: 9).isLoopback && SocketAddress.loopback(v6: isV6, port: 9).port == 9) }
        // All of 127.0.0.0/8, and an IPv6 address that only ends like the loopback one.
        #expect(SocketAddress(numeric: Array("127.200.3.4".utf8), port: 1)?.isLoopback == true && SocketAddress(numeric: Array("2001:db8::1".utf8), port: 1)?.isLoopback == false)
        for (text, isLoopback) in [
            ("::1", true), ("1:2:3:4::1", false), ("fe80::1", false), ("::2", false), ("::101", false), ("::", false), ("::ffff:127.0.0.1", true), ("::ffff:127.255.3.4", true),
            ("::ffff:128.0.0.1", false), ("::127.0.0.1", false), ("1::ffff:127.0.0.1", false), ("126.0.0.1", false), ("1.0.0.127", false),
        ] {
            #expect(try #require(SocketAddress(numeric: Array(text.utf8), port: 1)).isLoopback == isLoopback, "\(text)")
        }
    }

    /// One link-local address is another machine's on every link.
    @Test func `a scope is part of an address`() throws {
        let scoped = try #require(SocketAddress(numeric: Array("fe80::1%lo0".utf8), port: 1)), again = try #require(SocketAddress(numeric: Array("fe80::1%lo0".utf8), port: 2))
        let other = try #require(SocketAddress(numeric: Array("fe80::1".utf8), port: 1))
        #expect(scoped.isSame(as: again) && other.isSame(as: other) && !scoped.isSame(as: other) && scoped.bytes == other.bytes)
    }

    @Test func `paths`() throws {
        let room = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        #expect(SocketAddress(path: Array(repeating: 0x61, count: room)) == nil && SocketAddress(path: []) == nil)
        let longest = try #require(SocketAddress(path: Array(repeating: 0x61, count: room - 1)))
        #expect(longest.family == AF_UNIX && longest.bytes.isEmpty && !longest.isLoopback)
    }

    /// As the system tells of a socket.
    @Test func described() {
        for isV6 in [false, true] {
            let listener = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0), client = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
            defer {
                close(listener)
                close(client)
            }
            #expect(SocketAddress.loopback(v6: isV6, port: 0).withAddress { bind(listener, $0, $1) } == 0 && listen(listener, 1) == 0)
            let own = SocketAddress.described(listener, peer: false)
            #expect(own.address == (isV6 ? "::1" : "127.0.0.1") && own.port > 0)
            #expect(SocketAddress.described(listener, peer: true) == ("", 0))
            #expect(SocketAddress.loopback(v6: isV6, port: UInt16(own.port)).withAddress { connect(client, $0, $1) } == 0)
            #expect(SocketAddress.described(client, peer: true) == own)
        }
        #expect(SocketAddress.described(-1, peer: false) == ("", 0))
    }
}

struct MachTicksTests {
    @Test func `ticks are now's clock`() {
        let ticks = MachTicks(), before = now(), time = ticks.nanoseconds(mach_absolute_time()), after = now()
        // (Each clock rounds.)
        #expect(before <= time + 100 && time <= after + 100)
        #expect(ticks.nanoseconds(0) == 0)
        // Past what 64 bits hold on the way: a tick is 125/3 ns, or 1.
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        for ticks in [1, 3, 24_000_000, 1 << 56] as [UInt64] {
            let (high, low) = ticks.multipliedFullWidth(by: UInt64(info.numer))
            #expect(MachTicks().nanoseconds(ticks) == UInt64(info.denom).dividingFullWidth((high, low)).quotient)
        }
    }
}
