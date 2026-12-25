internal import BytesSockets
internal import Darwin

package struct ServerOptions: Sendable {
    package var port = 5201
    package var end = LocalEnd()
    /// Seconds without a client after which ``Server/runTest()`` returns; 0 for never.
    package var idleTimeout = 0
    /// Seconds; 0 for no limit.
    package var maximumDuration = 0
    /// Bits a second for all streams together, asked for or measured over ``rateInterval`` seconds; 0 for no limit.
    package var maximumRate: UInt64 = 0
    package var rateInterval = 5.0
    package var local = LocalOptions()

    package init() {}
}

/// The end that waits for tests, one after another.
package final class Server {
    package enum Outcome: Equatable, Sendable {
        case finished
        /// Nobody came (``ServerOptions/idleTimeout``).
        case idle
    }

    private let options: ServerOptions
    private let signals: SignalWatch
    private weak var observer: any TestObserver?
    /// Says whether a client may have its test, from its token.
    private let authorize: ((_ token: String?, Test) -> Bool)?
    private var address: SocketAddress?
    /// Where clients come in, and TCP's streams; -1 for none. It's kept from test to test, so that nobody finds the door shut in between.
    private var listener: Int32 = -1
    /// Where the next datagram stream comes in.
    private var datagramListener: Int32 = -1
    /// The port that's listened on, which the system chose if it was given as 0.
    package private(set) var port: Int

    package init(_ options: ServerOptions, _ observer: any TestObserver?, authorize: ((_ token: String?, Test) -> Bool)? = nil, catching signals: [Int32] = []) {
        self.options = options
        self.observer = observer
        self.authorize = authorize
        self.signals = SignalWatch(signals)
        port = options.port
    }

    deinit { stopListening() }

    /// Starts to listen, if it doesn't yet.
    ///
    /// - Throws: ``TestFailure/Code/listening``, which is final: nothing can be served.
    package func listen() throws(TestFailure) {
        guard listener < 0 else { return }
        if address == nil { address = try Sockets.listeningAddress(options.end, port: options.port, signals, .listening) }
        listener = try Sockets.listen(address!, options.end, isDatagrams: false, nil, .listening)
        port = SocketAddress.described(listener, peer: false).port
        address!.setPort(UInt16(port))
    }

    package func stopListening() {
        for descriptor in [listener, datagramListener] where descriptor >= 0 { close(descriptor) }
        (listener, datagramListener) = (-1, -1)
    }

    /// Waits for a client, and serves its test.
    ///
    /// - Throws: Why the test didn't come to its end, which the client has been told where it can be.
    package func runTest() throws(TestFailure) -> Outcome {
        try listen()
        let test = try Test(TestSettings(), options.local, isClient: false, port: port, signals, observer)
        test.tell(.listening)
        let deadline = options.idleTimeout > 0 ? Deadline(after: UInt64(options.idleTimeout) * 1_000_000_000, from: now()) : .none
        do throws(TestFailure) {
            var connection: Int32 = -1
            while connection < 0 {
                guard try signals.wait(listener, for: POLLIN, until: deadline) else { return .idle }
                connection = try accept(.accepting)
            }
            let control = ControlConnection(connection, signals)
            test.control = control
            (test.peerAddress, test.peerPort) = SocketAddress.described(connection, peer: true)
            try agree(test, control)
            try converse(test, control)
        } catch {
            try end(test, error)
            throw error
        }
        test.stopWorkers(senders: true, receivers: true)
        test.closeStreams()
        defer { restoreListener(test) }
        try test.control?.finish()
        return .finished
    }

    /// Puts an end to a test that went wrong.
    ///
    /// - Throws: Only when a signal comes meanwhile.
    private func end(_ test: Test, _ failure: TestFailure) throws(TestFailure) {
        defer { restoreListener(test) }
        test.stopTimers()
        switch failure.code {
        case .interrupted:
            if test.state == .running {
                test.stopWorkers(senders: true, receivers: true)
                test.finishMeasuring()
                test.state = .displayingResults
                test.tell(.finished)
            }
            try? test.control?.send(.serverTerminates)
        case .controlClosed: break
        default: test.control?.send(failure)
        }
        test.stopWorkers(senders: true, receivers: true)
        test.closeStreams()
        if failure.code != .interrupted { try test.control?.finish() }
    }

    /// Takes back what a test needed of the listener.
    private func restoreListener(_ test: Test) {
        if datagramListener >= 0 { close(datagramListener) }
        datagramListener = -1
        guard Self.needsOwnListener(test.settings) else { return }
        if listener >= 0 { close(listener) }
        listener = -1
    }

    /// Whether the test's streams need a listener with options of theirs: a connection has its window and its segments' size from the first packet on.
    private static func needsOwnListener(_ settings: TestSettings) -> Bool {
        !settings.isDatagrams && (settings.windowByteCount > 0 || settings.segmentByteCount > 0 || settings.hasNoDelay)
    }

    /// - Returns: -1 when there's nobody after all.
    private func accept(_ code: TestFailure.Code) throws(TestFailure) -> Int32 {
        let descriptor = Darwin.accept(listener, nil, nil)
        if descriptor < 0 {
            guard [EAGAIN, EINTR, ECONNABORTED].contains(errno) else { throw .system(code) }
            return -1
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        Sockets.set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, 1)
        return descriptor
    }

    /// Sends somebody away, who can come again later.
    private func refuse(_ descriptor: Int32) {
        var state = TestState.accessDenied.rawValue
        // Unsafe: `write` reads the byte. Safe: it's told there's one.
        _ = unsafe write(descriptor, &state, 1)
        close(descriptor)
    }

    // MARK: Agreeing

    private func agree(_ test: Test, _ control: ControlConnection) throws(TestFailure) {
        test.cookie = try control.read(ControlConnection.cookieByteCount, .receivingCookie)
        test.state = .exchangingParameters
        try control.send(.exchangingParameters)
        let message = try control.readMessage(atMost: ControlConnection.maximumParametersByteCount, .receivingParameters)
        test.tell(.message("get_parameters", message))
        test.settings = try TestSettings(message: message, hasFile: options.local.file != nil)
        try test.settings.check(maximumDuration: options.maximumDuration, maximumRate: options.maximumRate)
        if let authorize, !authorize(test.settings.authorizationToken, test) { throw TestFailure(.authorization) }

        if test.settings.isDatagrams {
            datagramListener = try Sockets.listen(address!, options.end, isDatagrams: true, nil, .streamListening)
        } else if Self.needsOwnListener(test.settings) {
            close(listener)
            listener = -1
            listener = try Sockets.listen(address!, options.end, isDatagrams: false, test.settings, .streamListening)
        }
        test.state = .creatingStreams
        try control.send(.creatingStreams)
        test.tell(.agreed)
    }

    // MARK: Streams

    /// How long a client may take to make its streams, and to say goodbye.
    private static let answerNanoseconds: UInt64 = 30_000_000_000

    private func createStreams(_ test: Test, _ control: ControlConnection) throws(TestFailure) {
        // Those that receive here come first.
        let receivingCount = test.receives ? test.settings.streamCount : 0, source = test.settings.isDatagrams ? datagramListener : listener
        let deadline = Deadline(after: Self.answerNanoseconds, from: now())
        test.queue.watchReading(control.descriptor, true)
        test.queue.watchReading(source, true)
        if test.settings.isDatagrams { test.queue.watchReading(listener, true) }
        while test.streams.count < test.settings.totalStreamCount {
            let count = test.queue.wait(until: deadline)
            guard count > 0 else { throw TestFailure(.nothingReceived) }
            for index in 0..<count {
                guard case let .readable(descriptor)? = test.queue.event(at: index) else { continue }
                if descriptor == control.descriptor {
                    // (Nothing is to be said now but that the client gives up.)
                    guard let state = try control.readState() else { throw TestFailure(.controlClosed) }
                    guard state == .clientTerminates else { throw TestFailure(.unknownMessage) }
                    throw TestFailure(.clientTerminated)
                } else if descriptor == listener, test.settings.isDatagrams {
                    let other = try accept(.accepting)
                    if other >= 0 { refuse(other) }
                } else if descriptor == datagramListener || descriptor == listener {
                    let isSender = test.streams.count >= receivingCount
                    let stream = test.settings.isDatagrams ? try acceptDatagrams(test, isSender: isSender) : try acceptStream(test)
                    guard stream >= 0 else { continue }
                    try test.addStream(stream, isSender: isSender)
                    if test.streams.count == test.settings.totalStreamCount { break }
                } else {
                    try signals.check()
                }
            }
        }
        if test.settings.isDatagrams {
            test.queue.forget(datagramListener)
            close(datagramListener)
            datagramListener = -1
        }
    }

    /// - Returns: -1 for somebody else, who's been refused.
    private func acceptStream(_ test: Test) throws(TestFailure) -> Int32 {
        let descriptor = try accept(.streamAccepting)
        guard descriptor >= 0 else { return -1 }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var cookie = [UInt8](repeating: 0, count: ControlConnection.cookieByteCount), received = 0
        let deadline = Deadline(after: ControlConnection.messageNanoseconds, from: now())
        while received < cookie.count {
            // Unsafe: `read` writes to the array. Safe: it's told what's left of it.
            let count = cookie.withUnsafeMutableBytes { unsafe read(descriptor, $0.baseAddress! + received, $0.count - received) }
            if count > 0 {
                received += count
                continue
            }
            var isAlive = false
            if count < 0, errno == EAGAIN || errno == EINTR {
                do throws(TestFailure) {
                    isAlive = try signals.wait(descriptor, for: POLLIN, until: deadline)
                } catch {
                    close(descriptor)
                    throw error
                }
            }
            guard isAlive else {
                close(descriptor)
                return -1
            }
        }
        guard cookie == test.cookie else {
            refuse(descriptor)
            return -1
        }
        do throws(TestFailure) {
            try Sockets.prepare(descriptor, test.settings)
        } catch {
            close(descriptor)
            throw error
        }
        return descriptor
    }

    /// A datagram says where a stream comes from: the socket it came to becomes that stream's, and a new one waits for the next.
    private func acceptDatagrams(_ test: Test, isSender: Bool) throws(TestFailure) -> Int32 {
        let descriptor = datagramListener
        var hello: UInt32 = 0, storage = sockaddr_storage(), count = socklen_t(MemoryLayout<sockaddr_storage>.size)
        // Unsafe: `recvfrom` fills the number and the address, which `connect` reads. Safe: each comes with its size.
        let isConnected = withUnsafeMutablePointer(to: &storage) { pointer in
            let address = unsafe UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: sockaddr.self)
            guard unsafe recvfrom(descriptor, &hello, 4, 0, address, &count) >= 0 else { return false }
            return unsafe connect(descriptor, address, count) == 0
        }
        guard isConnected else {
            if errno == EAGAIN { return -1 }
            throw .system(.streamAccepting)
        }
        test.queue.forget(descriptor)
        test.queue.watchReading(descriptor, false)
        // From here on the socket is the stream's, whatever happens to it.
        datagramListener = -1
        do throws(TestFailure) {
            try Sockets.prepareDatagrams(descriptor, &test.settings, isSender: isSender) { test.tell(.warning($0)) }
            datagramListener = try Sockets.listen(address!, options.end, isDatagrams: true, nil, .streamListening)
            test.queue.watchReading(datagramListener, true)
            var answer = hello == DatagramGreeting.oldHello ? DatagramGreeting.oldAnswer : DatagramGreeting.answer
            // Unsafe: `write` reads the number. Safe: it's told its size.
            guard unsafe write(descriptor, &answer, 4) == 4 else { throw .system(.streamWrite) }
        } catch {
            close(descriptor)
            throw error
        }
        return descriptor
    }

    // MARK: The test

    private func converse(_ test: Test, _ control: ControlConnection) throws(TestFailure) {
        try createStreams(test, control)
        var limit = RateLimit(options)
        test.state = .start
        try control.send(.start)
        test.begin()
        // The client says when it's over; one that doesn't has this much more time.
        if test.settings.duration > 0 { test.endDue = test.streams[0].fixedStart &+ UInt64(test.settings.duration + test.settings.omission + 40) * 1_000_000_000 }
        test.state = .running
        try control.send(.running)
        try test.startWorkers()
        // Others who come now are told that it's busy.
        if !test.settings.isDatagrams { test.queue.watchReading(listener, true) }

        while test.state != .done {
            let isRunning = test.state == .running
            let count = test.queue.wait(until: Deadline(time: isRunning ? test.nextDue : now() &+ Self.answerNanoseconds))
            var isReadable = false
            for index in 0..<count {
                guard case let .readable(descriptor)? = test.queue.event(at: index) else { continue }
                if descriptor == control.descriptor {
                    isReadable = true
                } else if descriptor == listener {
                    let other = try accept(.accepting)
                    if other >= 0 { refuse(other) }
                } else {
                    try signals.check()
                }
            }
            if isReadable { try handleMessage(test, control) } else if count == 0, !isRunning { throw TestFailure(.nothingReceived) }
            guard test.state == .running else { continue }
            test.tellFailures()
            if now() >= test.endDue {
                test.tell(.error("error - server test duration expired - test is terminated by the server"))
                throw TestFailure(.durationExpired)
            }
            if let byteCount = try test.serveTimers(), limit.isExceeded(byteCount) { throw TestFailure(.totalRate) }
        }
    }

    private func handleMessage(_ test: Test, _ control: ControlConnection) throws(TestFailure) {
        guard let state = try control.readState() else {
            test.tell(.error("the client has unexpectedly closed the connection"))
            throw TestFailure(.controlClosed)
        }
        let isExpected = switch state {
        case .end: test.state == .running
        case .done: test.state == .displayingResults
        case .clientTerminates: true
        default: false
        }
        guard isExpected else { throw TestFailure(.unknownMessage) }
        test.state = state
        switch state {
        case .end:
            let time = now()
            test.stopTimers()
            // (What has come is taken in first: it was sent in the test.)
            test.stopWorkers(senders: true, receivers: true)
            test.finishMeasuring(at: time)
            // (Whoever hears of it can still ask about the files.)
            test.tell(.ended)
            test.closeStreams()
            test.state = .exchangingResults
            try control.send(.exchangingResults)
            let others = try control.readMessage(atMost: ControlConnection.maximumResultsByteCount, .receivingResults)
            test.tell(.message("get_results", others))
            try test.takeResults(others)
            let results = test.results()
            test.tell(.message("send_results", results))
            try control.send(results, .sendingResults)
            test.state = .displayingResults
            try control.send(.displayingResults)
        case .done: test.tell(.finished)
        case .clientTerminates:
            test.stopTimers()
            test.stopWorkers(senders: true, receivers: true)
            test.finishMeasuring()
            test.state = .displayingResults
            test.tell(.finished)
            test.tell(.error("the client has terminated"))
            throw TestFailure(.controlClosed)
        default: break
        }
    }
}

/// `--server-bitrate-limit`: what all streams together moved, averaged over some intervals.
struct RateLimit {
    private let maximum: UInt64, seconds: Double
    private var byteCounts: [Int]
    private var count = 0

    init(_ options: ServerOptions) {
        maximum = options.maximumRate
        let interval = options.local.interval, intervals = interval > 0 ? max(Int((options.rateInterval / interval).rounded()), 1) : 1
        seconds = Double(intervals) * interval
        byteCounts = Array(repeating: 0, count: intervals)
    }

    /// Whether the last intervals were too fast, `byteCount` having been moved in the last.
    mutating func isExceeded(_ byteCount: Int) -> Bool {
        guard maximum > 0, seconds > 0 else { return false }
        byteCounts[count % byteCounts.count] = byteCount
        count += 1
        return count >= byteCounts.count && Double(byteCounts.reduce(0, +)) * 8 / seconds > Double(maximum)
    }
}
