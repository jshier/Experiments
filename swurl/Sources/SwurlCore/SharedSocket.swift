package import Bytes
internal import BytesQUIC
package import BytesSockets
internal import BytesSocketsAsync
package import Darwin
internal import Synchronization

// Several connections over QUIC at the same time on one UDP socket. Each has a connection ID, which the server puts in every packet, and a ``SocketLine``: its inbox, and a way to be told
// that something is there.
//
// Whoever reads the socket reads it for all, and puts each datagram into its connection's inbox. That's the thread that waits for all sockets (``SocketReadiness``), or, as long as there's only one
// connection and a thread waits for it, that thread: then it's as with a socket of its own but for a copy. Opening the packets is left to each connection's own thread or task.

/// A UDP socket that connections have in common. It's closed with the last who keeps it: they, and the ``SharedSocketStore`` for a while.
package final class SharedSocket: @unchecked Sendable {
    package let descriptor: Int32
    /// The most bytes a datagram for it may have.
    let slotByteCount: Int
    /// Whether it leads to one server. If not, each connection's datagrams go to an address, and only what comes from there is its.
    let isConnected: Bool

    /// Held for each send, and nothing else. When several threads are in `sendmsg_x` with one socket at a time, macOS 27.3 sends one's datagrams and drops the others', which it says it sent if the socket is
    /// connected; if it isn't, it says `EAGAIN`.
    fileprivate let sendingLock = ThreadLock()

    // (`@unchecked`: what follows is only used with the lock, and so is what its lines have. Not in a `Mutex`, as that one lock is for both.)
    private let lock = ThreadLock()
    private var lines: [UInt64: SocketLine] = [:]
    private var incoming: DatagramBatch
    private var spares = SpareBuffers(maximumByteCount: 1 << 20)
    /// Pipes that nobody waits with, both of whose ends are empty.
    private var pipes: [(reader: Int32, writer: Int32)] = []
    /// Whether the thread for all sockets reads. If not, there's one connection at most, whose thread does.
    private var isAttended = false
    /// Its way to be told, once that was needed.
    private var readiness: SocketReadiness?
    /// Whether it had an error, or a connection on it heard nothing, nor did anybody else meanwhile: no connection is begun on it any more.
    private var hasFailed = false, isDoubtful = false
    /// How many datagrams were somebody's.
    private var deliveredCount = 0
    /// Since when it has no connection, by `time`; `nil` while there's one.
    private var emptySince: UInt64?
    private let time: @Sendable () -> UInt64
    /// Those who got something since they were last told so.
    private var firstWithNews: SocketLine?

    /// Datagrams read in one go.
    fileprivate static let batchCount = 64
    /// The most one connection's inbox holds, in bytes. What comes then is lost, as with a full socket.
    private static let inboxByteCount = 2 << 20
    /// (Each thread that waits has one, and gives it back.)
    private static let sparePipeCount = 16

    /// - Parameters:
    ///   - descriptor: One ``QUICSession/open(_:from:_:)`` or ``open(_:_:)`` made. It's closed with this.
    ///   - time: As ``SocketStore/init(time:)``'s.
    package init(descriptor: Int32, isConnected: Bool, slotByteCount: Int, time: @escaping @Sendable () -> UInt64) {
        self.time = time
        self.descriptor = descriptor
        self.isConnected = isConnected
        self.slotByteCount = slotByteCount
        incoming = DatagramBatch(capacity: 8, maximumCapacity: Self.batchCount, slotByteCount: slotByteCount, telling: isConnected ? .none : .source)
    }

    deinit {
        readiness?.end()
        closePipes(but: 0)
        close(descriptor)
    }

    private func closePipes(but count: Int) {
        while pipes.count > count, let pipe = pipes.popLast() {
            close(pipe.reader)
            close(pipe.writer)
        }
    }

    /// One that isn't connected, or `nil` with `errno`.
    static func open(_ family: Int32, _ options: ConnectionOptions) -> Int32? {
        guard let descriptor = Descriptors.openSocket(family, SOCK_DGRAM) else { return nil }
        QUICSession.prepare(descriptor, family, options)
        return descriptor
    }

    fileprivate func withLock<Value>(_ body: (SharedSocket) -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }

    // MARK: Coming and going

    var lineCount: Int { withLock(\.lines.count) }
    var idleSince: UInt64? { withLock(\.emptySince) }

    /// A place for another connection, which waits in a thread until it says otherwise.
    ///
    /// - Parameter address: Where it leads, if the socket doesn't say.
    /// - Returns: `nil` if the socket is no good any more, or, with others on it, can't be watched.
    package func join(to address: SocketAddress?) -> SocketLine? {
        withLock { socket in
            if socket.lines.isEmpty {
                // (What still comes for those that are over is nobody's, and so is the word that a server has gone.)
                var rounds = 0
                while !socket.hasFailed, socket.read(), rounds < 8 { rounds += 1 }
            }
            guard !socket.hasFailed, !socket.isDoubtful, socket.lines.isEmpty || socket.attend() else { return nil }
            var id = UInt64.random(in: .min ... .max)
            while socket.lines[id] != nil { id = .random(in: .min ... .max) }
            let line = SocketLine(id, on: socket, to: address)
            line.heardCount = socket.deliveredCount
            socket.lines[id] = line
            socket.emptySince = nil
            return line
        }
    }

    /// A connection hears nothing: the way there may be blocked for this port. If others have heard something since, it's the server.
    fileprivate func doubt(_ line: SocketLine) {
        withLock { socket in
            if line.heardCount == socket.deliveredCount { socket.isDoubtful = true }
        }
    }

    fileprivate func leave(_ line: SocketLine, hasGoneSilent: Bool) {
        if hasGoneSilent { doubt(line) }
        withLock { socket in
            guard socket.lines.removeValue(forKey: line.id) != nil else { return }
            line.onNews = nil
            socket.returnPipe(of: line)
            line.inbox.removeAll()
            socket.spares.give(&line.inbox)
            if socket.lines.isEmpty {
                socket.isAttended = false
                socket.emptySince = socket.time()
                socket.closePipes(but: 1)
                socket.incoming.releaseMemory()
                socket.spares = SpareBuffers(maximumByteCount: 1 << 20)
            }
        }
    }

    // MARK: Reading, with the lock

    /// Has the thread for all sockets read from now on.
    ///
    /// - Returns: Whether it does; if not, `errno` says why.
    fileprivate func attend() -> Bool {
        guard !isAttended else { return true }
        if readiness == nil {
            readiness = SocketReadiness(descriptor) { [weak self] _ in self?.readForAll() }
            guard readiness != nil else { return false }
        }
        isAttended = true
        readiness!.call(at: 0)
        return true
    }

    /// The shared thread's turn.
    private func readForAll() {
        let hasMore = withLock { socket in
            guard socket.isAttended, !socket.hasFailed, let readiness = socket.readiness else { return false }
            // Whatever comes from here on is told. (The first answer may be of what's read now.)
            if !readiness.watchReading() { _ = readiness.watchReading() }
            var rounds = 0
            while rounds < 4 {
                guard socket.read() else { return false }
                rounds += 1
                // (An error that came after the last datagram is told by another look, and by nothing else.)
                if socket.incoming.isDrained, !socket.isConnected { return false }
            }
            return true
        }
        // (Others' sockets first.)
        if hasMore { readiness?.call(at: 0) }
    }

    /// Reads a batch, and gives each datagram to whom it's for.
    ///
    /// - Returns: Whether there was anything.
    private func read() -> Bool {
        let count = incoming.receive(from: descriptor)
        guard count > 0 else {
            let error = count == 0 ? ECONNABORTED : errno
            switch error {
            // (Of the system, which had no memory: what's there is read with what comes next.)
            case EAGAIN, ENOBUFS, ENOMEM: break
            default: fail(error)
            }
            return false
        }
        if isConnected {
            while !incoming.isEmpty { incoming.takeFirst { deliver($0.bytes, from: RawSpan()) } }
        } else {
            incoming.takeAllNamed { deliver($0, from: $1) }
        }
        tellThoseWithNews()
        return true
    }

    private func deliver(_ datagram: RawSpan, from source: RawSpan) {
        guard let line = QUICClientConnection.connectionID(of: datagram).flatMap({ lines[$0] }) ?? lineToReset(by: datagram, from: source) else { return }
        // (Whoever else sends something with a connection's ID guesses, or has seen it: it's not looked at.)
        if let address = line.address, !address.isNamed(source) { return }
        deliveredCount &+= 1
        line.heardCount = deliveredCount
        let byteCount = MemoryLayout<UInt32>.size + datagram.byteCount
        if line.inbox.freeCapacity < byteCount {
            let needed = line.inbox.unreadByteCount + byteCount
            guard needed <= Self.inboxByteCount else { return }
            var larger = spares.take(Swift.max(4096, needed, 2 * line.inbox.capacity))
            larger.append(copying: line.inbox.unread)
            line.inbox.removeAll()
            spares.give(&line.inbox)
            line.inbox = larger
        }
        let size: InlineArray<1, UInt32> = [UInt32(datagram.byteCount)]
        line.inbox.append(copying: size.span.bytes)
        line.inbox.append(copying: datagram)
        line.count += 1
        if line.count == 1 { hasNews(line) }
    }

    /// Whose server says that it knows nothing of the connection: such a datagram has no ID that means anything, but what the server said it would have.
    private func lineToReset(by datagram: RawSpan, from source: RawSpan) -> SocketLine? {
        // (They look like any short packet of 21 bytes or more: RFC 9000 §10.3.)
        guard datagram.byteCount >= 21, datagram.byte(at: 0) & 0x80 == 0 else { return nil }
        for line in lines.values where line.address?.isNamed(source) ?? true && line.resetTokens?.match(datagram) ?? false { return line }
        return nil
    }

    /// The system tells an error once, to whoever asks first: it's everybody's. What came before it is given out first.
    fileprivate func fail(_ error: Int32) {
        guard !hasFailed else { return }
        hasFailed = true
        var rounds = 0
        while rounds < 16, read() { rounds += 1 }
        for line in lines.values where line.error == 0 {
            line.error = error
            hasNews(line)
        }
        tellThoseWithNews()
    }

    private func hasNews(_ line: SocketLine) {
        guard !line.isWithNews else { return }
        line.isWithNews = true
        line.nextWithNews = firstWithNews
        firstWithNews = line
    }

    private func tellThoseWithNews() {
        while let line = firstWithNews {
            firstWithNews = line.nextWithNews
            line.nextWithNews = nil
            line.isWithNews = false
            line.tell()
        }
    }

    // MARK: A line's, with the lock

    /// Whether `line`'s thread reads the socket itself. That's settled when it has nothing else to read: nobody else does from then on.
    fileprivate func isReader(_ line: SocketLine) -> Bool {
        guard line.onNews == nil, lines.count == 1 else { return !isAttended }
        isAttended = false
        return true
    }

    /// Reads for the only line there is, up to a batch.
    fileprivate func readForLine(_ line: SocketLine) -> Bool {
        // (What's for nobody counts for the rounds, too.)
        for _ in 0..<8 where line.count < Self.batchCount { if !read() || incoming.isDrained { return true } }
        return false
    }

    fileprivate func lendPipe(to line: SocketLine) {
        guard line.pipe.reader < 0 else { return }
        if let pipe = pipes.popLast() ?? Descriptors.openPipe() { line.pipe = pipe }
    }

    fileprivate func returnPipe(of line: SocketLine) {
        guard line.pipe.reader >= 0 else { return }
        line.wakeUp()
        if pipes.count < Self.sparePipeCount { pipes.append(line.pipe) } else {
            close(line.pipe.reader)
            close(line.pipe.writer)
        }
        line.pipe = (-1, -1)
    }

    fileprivate func releaseInbox(of line: SocketLine, _ taken: inout ByteBuffer) {
        spares.give(&taken)
        spares.give(&line.inbox)
    }
}

/// A connection's part of a ``SharedSocket``.
package final class SocketLine: @unchecked Sendable {
    /// The connection's ID.
    package let id: UInt64
    let socket: SharedSocket
    /// Where it leads, if the socket doesn't say.
    let address: SocketAddress?

    // (`@unchecked`: what follows is only used with the socket's lock.)
    /// Datagrams, each after its size in 4 bytes, and how many.
    fileprivate var inbox = ByteBuffer(capacity: 0), count = 0
    /// What the socket, or whoever cancelled the connection, says once the inbox is empty; or 0.
    fileprivate var error: Int32 = 0, isCancelled = false
    /// The socket's count of datagrams when the last one came, or it began.
    fileprivate var heardCount = 0
    fileprivate var resetTokens: QUICResetTokens?
    /// How it's told that something came, with the socket's lock: `nil` for a thread, which waits with `poll`.
    fileprivate var onNews: (@Sendable () -> Void)?
    /// What wakes the thread. There's a byte in it if the thread was asleep and isn't any more, and only then.
    fileprivate var pipe: (reader: Int32, writer: Int32) = (-1, -1)
    fileprivate var isAsleep = false, isWoken = false
    fileprivate var isWithNews = false
    fileprivate var nextWithNews: SocketLine?

    fileprivate init(_ id: UInt64, on socket: SharedSocket, to address: SocketAddress?) {
        self.id = id
        self.socket = socket
        self.address = address
    }

    /// Has the next connection begin on another socket, unless somebody on this one has heard something since this connection did.
    package func doubt() { socket.doubt(self) }

    /// Ends the connection's part: what comes for it is dropped. It has to be called.
    ///
    /// - Parameter hasGoneSilent: Whether the server didn't answer, or not any more.
    package func leave(hasGoneSilent: Bool) { socket.leave(self, hasGoneSilent: hasGoneSilent) }

    /// Has whoever waits for the connection hear that it's over, now or later.
    package func cancel() {
        socket.withLock { _ in
            (error, isCancelled) = (ECONNABORTED, true)
            tell()
        }
    }

    // MARK: Receiving

    /// Takes all that has come.
    ///
    /// - Parameter datagrams: An empty buffer, which the next ones will go into.
    /// - Returns: How many there are; if none, the error; and whether that's surely all for now.
    package func take(_ datagrams: inout ByteBuffer) -> (count: Int, error: Int32, isDrained: Bool) {
        socket.withLock { socket in
            var isDrained = true
            // (However much comes.)
            if isCancelled { return (0, error, true) }
            if socket.isReader(self) { isDrained = socket.readForLine(self) }
            guard count > 0 else { return (0, error, isDrained) }
            defer { count = 0 }
            swap(&datagrams, &inbox)
            // (The error is told by itself: that it's there may have been told along with the datagrams.)
            if error != 0 { onNews?() }
            return (count, 0, isDrained && error == 0 && count < SharedSocket.batchCount)
        }
    }

    /// Whether there's something to take.
    var hasNews: Bool { socket.withLock { _ in count > 0 || error != 0 } }
    /// Whether the connection has the socket to itself just now.
    var isAlone: Bool { socket.withLock { $0.isReader(self) } }

    func publish(_ tokens: QUICResetTokens) { socket.withLock { _ in resetTokens = tokens } }

    /// Gives back the memory of an inbox that's empty, and of `datagrams`.
    package func releaseMemory(_ datagrams: inout ByteBuffer) { socket.withLock { $0.releaseInbox(of: self, &datagrams) } }

    // MARK: Sending

    /// As ``DatagramBatch/send(to:)``.
    package func send(_ datagrams: inout DatagramBatch) -> Int32 {
        guard !datagrams.isEmpty else { return 0 }
        socket.sendingLock.lock()
        let error = address.map { datagrams.send(to: socket.descriptor, at: $0) } ?? datagrams.send(to: socket.descriptor)
        socket.sendingLock.unlock()
        // (Of a socket that isn't connected, an error is about where this one's go.)
        guard address == nil else { return error }
        switch error {
        case 0, EAGAIN, ENOBUFS, EMSGSIZE: break
        default: socket.withLock { $0.fail(error) }
        }
        return error
    }

    // MARK: Waiting

    /// Has `onNews` called whenever there's something to take after there was nothing: with the socket's lock, so it does no more than tell somebody. If there's something now, that's told too.
    ///
    /// - Returns: Whether that can be had; if not, `errno` says why.
    package func wait(telling onNews: @escaping @Sendable () -> Void) -> Bool {
        socket.withLock { socket in
            guard socket.attend() else { return false }
            socket.returnPipe(of: self)
            self.onNews = onNews
            if count > 0 || error != 0 { onNews() }
            return true
        }
    }

    /// Has a thread wait for it again, with ``beginWaiting()``.
    package func waitInThread() { socket.withLock { _ in onNews = nil } }

    /// What to `poll` for until something comes: the socket, if nobody else reads it, and what tells of what others have read. `nil` if something has.
    ///
    /// ``endWaiting()`` has to be called afterwards.
    package func beginWaiting() -> (socket: pollfd, bell: pollfd)? {
        socket.withLock { socket in
            guard count == 0, error == 0 else { return nil }
            // (Without a pipe to be had, whoever waits looks again in a while.)
            socket.lendPipe(to: self)
            isAsleep = pipe.reader >= 0
            return (pollfd(fd: socket.isReader(self) ? socket.descriptor : -1, events: Int16(POLLIN), revents: 0), pollfd(fd: pipe.reader, events: Int16(POLLIN), revents: 0))
        }
    }

    /// Whether it can be told of what comes while it waits.
    var hasBell: Bool { socket.withLock { _ in onNews != nil || pipe.reader >= 0 } }

    package func endWaiting() { socket.withLock { $0.returnPipe(of: self) } }

    /// (With the lock.)
    fileprivate func wakeUp() {
        isAsleep = false
        guard isWoken else { return }
        isWoken = false
        var byte: UInt8 = 0
        // Unsafe: `read` writes a byte. Safe: it's told that it's one. (It's there: see ``tell()``.)
        while unsafe read(pipe.reader, &byte, 1) < 0, errno == EINTR {}
    }

    /// (With the lock.)
    fileprivate func tell() {
        if let onNews { return onNews() }
        guard isAsleep, !isWoken else { return }
        var byte: UInt8 = 0
        // Unsafe: `write` reads a byte. Safe: it's told that it's one. (There's room: it's the only one.)
        while true {
            let count = unsafe write(pipe.writer, &byte, 1)
            if count == 1 { isWoken = true }
            if count >= 0 || errno != EINTR { return }
        }
    }
}

/// The sockets that connections of a ``ConnectionContext`` have in common, by what they're for.
///
/// Nothing runs by itself: one that nobody has used for five seconds is closed when the store is next used, or ends, and so are the oldest where more than four are without a connection.
package final class SharedSocketStore: Sendable {
    enum Key {
        case server(SocketStore.Key)
        case all(family: Int32, trafficClass: Int32)

        func isSame(as other: Key) -> Bool {
            switch (self, other) {
            case let (.server(key), .server(other)): key.isSame(as: other)
            case let (.all(family, trafficClass), .all(otherFamily, otherClass)): family == otherFamily && trafficClass == otherClass
            default: false
            }
        }
    }

    // (`@unchecked`: what changes is only used with the lock.)
    private let state = Mutex<[(key: Key, socket: SharedSocket)]>([])
    let time: @Sendable () -> UInt64

    /// - Parameter time: As ``SocketStore/init(time:)``'s.
    init(time: @escaping @Sendable () -> UInt64) { self.time = time }

    /// A place on the socket for `key`, if there's one that's good; or else on the one that `open` makes.
    ///
    /// - Returns: `nil` with `errno` if there's none.
    func join(_ key: Key, to address: SocketAddress?, opening open: () -> SharedSocket?) -> SocketLine? {
        let (line, old) = state.withLock { entries -> (SocketLine?, [SharedSocket]) in
            var old = removeOld(&entries)
            if let index = entries.firstIndex(where: { $0.key.isSame(as: key) }) {
                if let line = entries[index].socket.join(to: address) { return (line, old) }
                // (Those who are on it keep it.)
                old.append(entries.remove(at: index).socket)
            }
            guard let socket = open(), let line = socket.join(to: address) else { return (nil, old) }
            entries.append((key, socket))
            return (line, old)
        }
        // (Closed after the lock is let go of.)
        withExtendedLifetime(old) {}
        return line
    }

    func closeOld() { withExtendedLifetime(state.withLock { removeOld(&$0) }) {} }

    /// Forgets all, or those without a connection: each is closed with its last one.
    ///
    /// - Returns: Whether any was closed by that.
    @discardableResult
    func closeAll(isIdle: Bool = false) -> Bool {
        let removed = state.withLock { entries in
            let removed = entries.filter { !isIdle || $0.socket.lineCount == 0 }
            entries.removeAll { entry in removed.contains { $0.socket === entry.socket } }
            return removed
        }
        return removed.contains { $0.socket.lineCount == 0 }
    }

    var count: Int { state.withLock { $0.count } }

    private func removeOld(_ entries: inout [(key: Key, socket: SharedSocket)]) -> [SharedSocket] {
        guard !entries.isEmpty else { return [] }
        let time = time(), idle = entries.compactMap { entry in entry.socket.idleSince.map { (since: $0, socket: entry.socket) } }.sorted { $0.since > $1.since }
        guard !idle.isEmpty else { return [] }
        let old = idle.enumerated().filter { $0.offset >= SocketStore.maximumCount || time < $0.element.since || time - $0.element.since >= SocketStore.lifetime }.map(\.element.socket)
        if !old.isEmpty { entries.removeAll { entry in old.contains { $0 === entry.socket } } }
        return old
    }
}

extension ConnectionContext {
    /// A place for a connection on `route` to `address` on a socket it has in common with others; `nil` if it's to have one for itself, or there's none to be had.
    func line(for route: Route, to address: SocketAddress, _ options: ConnectionOptions) -> SocketLine? {
        guard route.mayShareSockets else { return nil }
        switch options.datagramSockets {
        case .own, .handedOn: return nil
        case .sharedPerServer:
            let key = SharedSocketStore.Key.server(SocketStore.Key(route: route, address: address, trafficClass: options.trafficClass))
            let store = sharedSockets
            return store.join(key, to: nil) {
                QUICSession.open(address, from: nil, options).map { SharedSocket(descriptor: $0, isConnected: true, slotByteCount: QUICSession.receiveByteCount(isLoopback: address.isLoopback), time: store.time) }
            }
        case .sharedByAll:
            let store = sharedSockets
            return store.join(.all(family: address.family, trafficClass: options.trafficClass), to: address) {
                SharedSocket.open(address.family, options).map { SharedSocket(descriptor: $0, isConnected: false, slotByteCount: QUICSession.receiveByteCount(isLoopback: true), time: store.time) }
            }
        }
    }
}
