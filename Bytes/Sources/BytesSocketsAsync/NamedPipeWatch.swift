internal import Bytes
internal import BytesSockets
internal import Darwin
internal import Synchronization

/// Says when a named pipe (`mkfifo`) has something to read, or has ended, to those who wait with `poll` or `kevent`: neither hears of what's written to one while it waits, nor
/// of its last writer's going. `select` does, so a thread waits with that, and passes it on by a socket, which all three hear of.
///
/// ```swift
/// let watch = NamedPipeWatch(for: descriptor)      // nil for anything else, which is waited for itself
/// …
/// watch?.arm()
/// poll(watch?.descriptor ?? descriptor, …)
/// watch?.disarm()
/// read(watch?.pipe ?? descriptor, …)                // EAGAIN: nothing yet
/// ```
///
/// It never reads from the pipe: what nobody has taken is there for the next who has it. One thread at a time uses it.
public final class NamedPipeWatch: Sendable {
    /// The pipe, to be read from: opened once more, so that reading doesn't wait, whatever others that have it want. (Its end is told to who waits only until somebody has read it, but
    /// to who reads at any time.)
    public let pipe: Int32
    /// What to wait for, once armed: it's readable when the pipe may be, or has ended.
    public let descriptor: Int32
    private let isArmed = Atomic(false)

    /// - Parameter given: Stays the caller's, who may close it at any time.
    /// - Returns: `nil` if it isn't a named pipe, or there's no thread or descriptor to be had.
    public init?(for given: Int32) {
        guard let (pipe, neverWaits) = Self.reopen(given) else { return nil }
        guard let (own, threads) = Descriptors.openPair() else {
            close(pipe)
            return nil
        }
        let watched = fcntl(pipe, F_DUPFD_CLOEXEC, 0)
        let isStarted = watched >= 0 && startDetachedThread {
            Self.watch(watched, for: threads, answersFirst: neverWaits)
            close(watched)
            close(threads)
        }
        (self.pipe, descriptor) = (pipe, own)
        // (From here on `deinit` closes those two.)
        guard isStarted else {
            if watched >= 0 { close(watched) }
            close(threads)
            return nil
        }
    }

    /// The thread hears that by its end of the two.
    deinit {
        close(descriptor)
        close(pipe)
    }

    /// Has ``descriptor`` become readable once the pipe is. (Asked again before that, it's the same wait.)
    public func arm() {
        guard !isArmed.exchange(true, ordering: .relaxed) else { return }
        _ = SocketCalls.send(Self.word.span.bytes, to: descriptor)
    }

    /// ``descriptor`` has nothing to say until it's armed again: before the pipe is read. (While nothing has come, the wait goes on.)
    public func disarm() {
        var answer = ByteBuffer(capacity: 1)
        if answer.receive(from: descriptor, MSG_DONTWAIT) > 0 { isArmed.store(false, ordering: .relaxed) }
    }

    /// Each word that comes is a wait, and is answered with one.
    ///
    /// - Parameter answersFirst: The first at once: whoever reads finds out what there is, an end that was read before among it, of which no wait would tell.
    private static func watch(_ pipe: Int32, for owner: Int32, answersFirst: Bool) {
        var order = ByteBuffer(capacity: 1), isKnown = answersFirst
        while order.receive(from: owner) > 0 {
            order.removeAll()
            while !isKnown {
                let isReadable = waitUntilReadable([pipe, owner], .none)
                // (Nobody gives a second order before the first is answered: whoever does has gone.)
                if isReadable[1] { return }
                isKnown = isReadable[0]
            }
            isKnown = false
            guard SocketCalls.send(word.span.bytes, to: owner) > 0 else { return }
        }
    }

    private static let word: [UInt8] = [1]
    /// `S_IFIFO`, which Swift has as a function that each launch would look up.
    private static var namedPipe: mode_t { 0o010000 }

    /// Another descriptor for a pipe that was opened by a name, if it's one: a pipe without one has no path, though `fstat` says the same of both.
    ///
    /// - Returns: Whether reading never waits, too. (Another may have the name by now, or nobody: then it's the one that was given.)
    private static func reopen(_ given: Int32) -> (pipe: Int32, neverWaits: Bool)? {
        // Unsafe: C writes structures, and a path of at most `MAXPATHLEN` bytes that ends in a zero. Safe: each is given what it takes.
        var status = stat(), other = stat()
        guard unsafe fstat(given, &status) == 0, status.st_mode & S_IFMT == namedPipe else { return nil }
        let (hasName, opened) = withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { path in
            guard unsafe fcntl(given, F_GETPATH, path.baseAddress!) != -1 else { return (false, Int32(-1)) }
            return unsafe (true, open(path.baseAddress!, O_RDONLY | O_NONBLOCK | O_CLOEXEC, 0))
        }
        guard hasName else { return nil }
        if opened >= 0 {
            if unsafe fstat(opened, &other) == 0, other.st_dev == status.st_dev, other.st_ino == status.st_ino { return (opened, true) }
            close(opened)
        }
        let copy = fcntl(given, F_DUPFD_CLOEXEC, 0)
        return copy >= 0 ? (copy, false) : nil
    }
}
