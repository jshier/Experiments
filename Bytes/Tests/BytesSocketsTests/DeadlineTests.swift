import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import Foundation
import Testing

struct DeadlineTests {
    @Test func `after a time`() {
        #expect(Deadline(after: 5, from: 10).time == 15 && !Deadline(after: 5, from: 10).isNone)
        // None at all, and one past the clock's end.
        for deadline in [Deadline.none, .in(.seconds(Int64.max)), Deadline(after: 5, from: .max - 4), Deadline(after: .max, from: 1)] {
            #expect(deadline.isNone && deadline.time == .max && deadline.pollTimeout == -1)
        }
    }

    @Test func `no time at all`() {
        #expect(Deadline(after: 0, from: 10).time == 10 && Deadline(after: 0, from: 10).pollTimeout == 0)
        for duration in [Duration.zero, .seconds(-5)] {
            let before = now(), deadline = Deadline.in(duration)
            #expect(deadline.time >= before && deadline.time <= now() && deadline.pollTimeout == 0)
        }
        let before = now(), deadline = Deadline.in(.milliseconds(1_500))
        #expect(deadline.time >= before + 1_500_000_000 && deadline.time <= now() + 1_500_000_000)
    }

    @Test func `the earlier one`() {
        #expect(Deadline(time: 3).earlier(Deadline(time: 4)).time == 3 && Deadline(time: 4).earlier(Deadline(time: 3)).time == 3)
        #expect(Deadline.none.earlier(Deadline(time: 4)).time == 4 && Deadline.none.earlier(.none).isNone)
    }

    /// Milliseconds, never fewer than are left.
    @Test func `what poll takes`() {
        #expect(Deadline(time: 0).pollTimeout == 0 && Deadline(time: now()).pollTimeout == 0)
        let distant = Deadline(time: .max - 1).pollTimeout
        #expect(distant == .max)
        for nanoseconds in [1_000_000_000, 60_000_000_001] as [UInt64] {
            let before = now(), timeout = UInt64(Deadline(time: before + nanoseconds).pollTimeout), after = now()
            #expect(timeout * 1_000_000 + (after - before) >= nanoseconds && timeout <= nanoseconds / 1_000_000 + 1)
        }
    }
}

struct WaitingTests {
    @Test func `something to read, or an end, or neither`() {
        var ends: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0)
        #expect(waitUntilReady(ends[0], for: Int16(POLLIN), Deadline(time: 1)) == 0)
        #expect(waitUntilReady(ends[1], for: Int16(POLLOUT), .none) & Int16(POLLOUT) != 0)
        #expect(write(ends[1], [7], 1) == 1)
        #expect(waitUntilReady(ends[0], for: Int16(POLLIN), .none) & Int16(POLLIN) != 0)
        var byte: UInt8 = 0
        #expect(read(ends[0], &byte, 1) == 1 && byte == 7)
        close(ends[1])
        #expect(waitUntilReady(ends[0], for: Int16(POLLIN), .none) != 0)
        close(ends[0])
    }

    /// So many bytes at once, or the end, or as long as it takes.
    @Test func gathering() {
        var ends: [Int32] = [-1, -1], gathering = SocketGathering()
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        let few = gathering.wait(ends[0], atLeast: 1, nanoseconds: 0)
        #expect(!few)
        #expect(write(ends[1], [UInt8](repeating: 0, count: 100), 100) == 100)
        let enough = gathering.wait(ends[0], atLeast: 100, nanoseconds: 60_000_000_000), tooMany = gathering.wait(ends[0], atLeast: 101, nanoseconds: 1000)
        #expect(enough && !tooMany)
        close(ends[1])
        let ended = gathering.wait(ends[0], atLeast: 1000, nanoseconds: 60_000_000_000)
        #expect(ended)
        close(ends[0])
    }
}

/// `waitUntilReadable`, on what `kevent` can't wait for.
@Suite(.ownThreads(timeLimit: .minutes(1)))
struct NamedPipeWaitTests {
    @Test func `bytes that come during the wait`() throws {
        let directory = try TemporaryDirectory(prefix: "sockets")
        defer { directory.remove() }
        let path = directory.path("pipe").path
        #expect(mkfifo(path, 0o600) == 0)
        let reader = open(path, O_RDONLY | O_NONBLOCK), writer = open(path, O_WRONLY)
        defer { close(reader) }
        #expect(waitUntilReadable([reader], Deadline(time: 0)) == [false])
        let thread = JoinableThread { _ = Darwin.write(writer, "x", 1) }
        #expect(waitUntilReadable([reader], .none) == [true])
        thread?.join()
        var byte: UInt8 = 0
        #expect(read(reader, &byte, 1) == 1)
        // Its end is something to read too, and the other descriptor isn't.
        var ends: (Int32, Int32) = (-1, -1)
        withUnsafeMutableBytes(of: &ends) { _ = pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self)) }
        close(writer)
        #expect(waitUntilReadable([ends.0, reader], .none) == [false, true])
        close(ends.0)
        close(ends.1)
    }
}
