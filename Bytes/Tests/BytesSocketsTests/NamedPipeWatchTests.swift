import Bytes
import BytesSockets
import BytesSocketsAsync
import BytesTesting
import BytesTestSupport
import Darwin
import Foundation
import Testing

/// A named pipe's news by `poll`.
@Suite struct NamedPipeWatchTests {
    /// One with a reader, who doesn't wait for a writer, and its name.
    private static func makePipe(in directory: TemporaryDirectory) throws -> (path: String, reader: Int32) {
        let path = directory.url.appending(path: "pipe").path(percentEncoded: false)
        try #require(mkfifo(path, 0o600) == 0)
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        try #require(reader >= 0)
        return (path, reader)
    }

    private static func isReadable(_ descriptor: Int32, until deadline: Deadline = Deadline(time: 0)) -> Bool { waitUntilReady(descriptor, for: Int16(POLLIN), deadline) != 0 }

    private static func read(_ descriptor: Int32) -> Int {
        var bytes = [UInt8](repeating: 0, count: 100)
        return Darwin.read(descriptor, &bytes, bytes.count)
    }

    @Test(.timeLimit(.minutes(1))) func news() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (path, reader) = try Self.makePipe(in: directory)
        defer { close(reader) }
        let writer = open(path, O_WRONLY), watch = try #require(NamedPipeWatch(for: reader))
        // Nothing is said unasked. The first answer says only that one may look.
        #expect(!Self.isReadable(watch.descriptor))
        watch.arm()
        #expect(Self.isReadable(watch.descriptor, until: .none))
        watch.disarm()
        #expect(!Self.isReadable(watch.descriptor) && Self.read(watch.pipe) == -1 && errno == EAGAIN)
        // What comes while it's waited for; and arming twice is one wait.
        watch.arm()
        watch.arm()
        watch.disarm()
        #expect(!Self.isReadable(watch.descriptor))
        #expect(write(writer, "de", 2) == 2 && Self.isReadable(watch.descriptor, until: .none))
        watch.disarm()
        #expect(!Self.isReadable(watch.descriptor) && Self.read(watch.pipe) == 2)
        // What was there before.
        #expect(write(writer, "abc", 3) == 3)
        watch.arm()
        #expect(Self.isReadable(watch.descriptor, until: .none))
        watch.disarm()
        #expect(Self.read(watch.pipe) == 3)
        // The end.
        watch.arm()
        close(writer)
        #expect(Self.isReadable(watch.descriptor, until: .none))
        watch.disarm()
        #expect(Self.read(watch.pipe) == 0)
        // `select` has nothing to say of it once it was read: for the next, too.
        #expect(waitUntilReadable([reader], Deadline(time: 0)) == [false])
        let next = try #require(NamedPipeWatch(for: reader))
        next.arm()
        #expect(Self.isReadable(next.descriptor, until: .none) && Self.read(next.pipe) == 0)
    }

    /// The name is gone, or another's: it's the one that was given.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func withoutItsName(isAnothers: Bool) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (path, reader) = try Self.makePipe(in: directory), writer = open(path, O_WRONLY)
        defer { for descriptor in [reader, writer] { close(descriptor) } }
        #expect(unlink(path) == 0 && (!isAnothers || mkfifo(path, 0o600) == 0))
        let watch = try #require(NamedPipeWatch(for: reader))
        watch.arm()
        watch.disarm()
        #expect(write(writer, "abc", 3) == 3 && Self.isReadable(watch.descriptor, until: .none))
        #expect(Self.read(watch.pipe) == 3)
    }

    /// By a descriptor that `select` doesn't take unless it's asked by another name.
    @Test(.timeLimit(.minutes(1))) func largeDescriptors() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (path, reader) = try Self.makePipe(in: directory), writer = open(path, O_WRONLY)
        defer { close(reader) }
        var limit = rlimit()
        try #require(getrlimit(RLIMIT_NOFILE, &limit) == 0)
        // (Where no more than that may be open there's nothing to see.)
        let large = fcntl(reader, F_DUPFD_CLOEXEC, FD_SETSIZE + 100)
        try #require(large >= 0 || limit.rlim_cur <= rlim_t(FD_SETSIZE + 100))
        guard large >= 0 else { return }
        defer { close(large) }
        #expect(waitUntilReadable([large, -1], Deadline(time: 0)) == [false, false])
        #expect(write(writer, "a", 1) == 1 && waitUntilReadable([-1, large], .none) == [false, true] && Self.read(large) == 1)
        #expect(waitUntilReadable([large], Deadline(time: 0)) == [false])
        close(writer)
        #expect(waitUntilReadable([large, reader], .none) == [true, true])
        #expect(waitUntilReadable([], Deadline(time: 0)) == [])
    }

    /// The thread goes with its owner, whether it waits for the pipe or for an order: its end of the pipe is closed then, and a writer hears of it once the reader is gone too.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func end(isArmed: Bool) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (path, reader) = try Self.makePipe(in: directory), writer = open(path, O_WRONLY)
        defer { close(writer) }
        do {
            let watch = try #require(NamedPipeWatch(for: reader))
            if isArmed {
                // (Past the first answer, which comes at once.)
                watch.arm()
                #expect(Self.isReadable(watch.descriptor, until: .none))
                watch.disarm()
                watch.arm()
            }
            withExtendedLifetime(watch) {}
        }
        close(reader)
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        while write(writer, "x", 1) == 1 { sched_yield() }
        #expect(errno == EPIPE)
    }

    @Test func otherDescriptors() throws {
        let pipe = try #require(Descriptors.openPipe()), pair = try #require(Descriptors.openPair()), file = open("/dev/null", O_RDONLY)
        defer { for descriptor in [pipe.reader, pipe.writer, pair.0, pair.1, file] { close(descriptor) } }
        for descriptor in [pipe.reader, pair.0, file, -1] { #expect(NamedPipeWatch(for: descriptor) == nil) }
        for descriptor in [pair.0, pair.1] { #expect(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0) }
    }
}
