internal import Bytes
internal import BytesSockets
internal import Darwin

/// What a client is told besides the test.
package struct ClientOptions: Sendable {
    package var host = ""
    package var port = 5201
    package var end = LocalEnd()
    /// `nil` for the system's patience.
    package var connectTimeout: UInt64?
    package var local = LocalOptions()

    package init() {}
}

/// The end that asks for a test, and says when it's over.
package final class Client {
    package let test: Test
    private let options: ClientOptions
    private let signals: SignalWatch
    /// The server's addresses; once one has answered, only that.
    private var addresses: [SocketAddress] = []
    /// Makes ``TestSettings/authorizationToken``, as late as can be: it has the time in it.
    private let makeToken: (() throws(TestFailure) -> String)?

    package init(
        _ options: ClientOptions, _ settings: TestSettings, _ observer: any TestObserver?, makeToken: (() throws(TestFailure) -> String)? = nil, catching signals: [Int32] = []
    ) throws(TestFailure) {
        self.options = options
        self.makeToken = makeToken
        self.signals = SignalWatch(signals)
        test = try Test(settings, options.local, isClient: true, port: options.port, self.signals, observer)
        test.peerName = options.host
    }

    /// Runs the test.
    ///
    /// - Throws: Why it didn't come to its end. What was measured until then has been told (``TestEvent/finished``) where iperf3 tells it.
    package func run() throws(TestFailure) {
        do throws(TestFailure) {
            try connect()
            try converse()
            if let failure = test.failure { throw failure }
        } catch {
            if error.code == .interrupted {
                finishEarly()
                try? test.control?.send(.clientTerminates)
            }
            test.cleanUp()
            throw error
        }
    }

    // MARK: The conversation

    private func connect() throws(TestFailure) {
        let found = try Sockets.lookUp(options.host, port: options.port, family: options.end.family, signals, .connecting)
        // The control connection has a port of the system's choice: `--cport` is for streams.
        let deadline = options.connectTimeout.map { Deadline(after: $0, from: now()) } ?? .none
        let (descriptor, address) = try Sockets.connect(to: found, options.end, localPort: 0, isDatagrams: false, nil, until: deadline, signals, .connecting)
        addresses = [address]
        let control = ControlConnection(descriptor, signals)
        test.control = control
        (test.peerAddress, test.peerPort) = SocketAddress.described(descriptor, peer: true)
        test.cookie = ControlConnection.makeCookie()
        try control.write(test.cookie, .sendingCookie)

        let segment = Int(SocketOptions.value(descriptor, IPPROTO_TCP, TCP_MAXSEG) ?? 0)
        if 1...65507 ~= segment { test.segmentByteCount = segment } else { test.tell(.warning("Ignoring nonsense TCP MSS \(segment)")) }
        // What the control connection's path takes in one packet, a datagram's does too.
        if test.settings.isDatagrams, test.settings.blockByteCount == 0 {
            test.settings.blockByteCount = test.segmentByteCount > 0 ? test.segmentByteCount : TestSettings.defaultDatagramByteCount
            test.hasMeasuredBlocks = test.segmentByteCount > 0
        }
        test.tell(.controlConnected)
        if test.settings.isDatagrams, test.segmentByteCount > 0, test.settings.blockByteCount > test.segmentByteCount {
            test.tell(.warning("UDP block size \(test.settings.blockByteCount) exceeds TCP MSS \(test.segmentByteCount), may result in fragmentation / drops"))
        }
    }

    /// How long the server may take for its next word, while nothing is being measured.
    private static let answerNanoseconds: UInt64 = 30_000_000_000

    private func converse() throws(TestFailure) {
        let control = test.control!
        test.queue.watchReading(control.descriptor, true)
        while test.state != .done {
            let isRunning = test.state == .running
            var due = isRunning ? test.nextDue : now() &+ Self.answerNanoseconds
            if isRunning, test.hasReachedGoal { due = 0 }
            let count = test.queue.wait(until: Deadline(time: due))
            var isReadable = false
            for index in 0..<count {
                if case let .readable(descriptor)? = test.queue.event(at: index) {
                    if descriptor == control.descriptor { isReadable = true } else { try signals.check() }
                }
            }
            if isReadable { try handleMessage(control) } else if count == 0, !isRunning { throw TestFailure(.receivingMessage, systemError: ETIMEDOUT) }
            guard test.state == .running, isRunning else { continue }
            test.tellFailures()
            // (What an interval that ends with the test has is measured with the end.)
            if !test.isOmitting, now() >= test.endDue || test.hasReachedGoal { try end(control) } else { _ = try test.serveTimers() }
        }
    }

    private func handleMessage(_ control: ControlConnection) throws(TestFailure) {
        guard let state = try control.readState() else { throw TestFailure(.controlClosed) }
        let previous = test.state
        // Each comes once, after the one before it; the others are about the end, and can come at any time.
        let isExpected = switch state {
        case .exchangingParameters: previous == .idle
        case .creatingStreams: previous == .exchangingParameters
        case .start: previous == .creatingStreams
        case .running: previous == .start
        case .exchangingResults: previous == .end
        case .displayingResults: previous == .exchangingResults
        case .serverTerminates, .accessDenied, .serverError: true
        case .done, .end, .clientTerminates, .idle: false
        }
        guard isExpected else { throw TestFailure(.unknownMessage) }
        test.state = state
        switch state {
        case .exchangingParameters:
            if let makeToken { test.settings.authorizationToken = try makeToken() }
            let message = test.settings.message
            test.tell(.message("send_parameters", message))
            try control.send(message, .sendingParameters)
            test.tell(.agreed)
        case .creatingStreams:
            if test.sends { try createStreams(isSender: true) }
            if test.receives { try createStreams(isSender: false) }
        case .start:
            test.begin()
            if test.settings.duration > 0 { test.endDue = test.streams[0].fixedStart &+ UInt64(test.settings.duration + test.settings.omission) * 1_000_000_000 }
        case .running: try test.startWorkers()
        case .exchangingResults:
            // What the server sent until it stopped has come before this.
            test.stopWorkers(senders: true, receivers: true)
            let results = test.results()
            test.tell(.message("send_results", results))
            try control.send(results, .sendingResults)
            let others = try control.readMessage(atMost: ControlConnection.maximumResultsByteCount, .receivingResults)
            test.tell(.message("get_results", others))
            try test.takeResults(others)
        case .displayingResults:
            test.stopWorkers(senders: true, receivers: true)
            test.tell(.finished)
            test.closeStreams()
            try control.send(.done)
            test.state = .done
            try control.finish()
        case .serverTerminates:
            finishEarly()
            throw TestFailure(.serverTerminated)
        case .accessDenied: throw TestFailure(.accessDenied)
        case .serverError:
            let failure = try control.readFailure()
            test.tell(.error("SERVER ERROR - \(failure.message)\(failure.systemError > 0 ? ", errno: \(String(systemError: failure.systemError))" : "")"))
            throw failure
        case .done, .end, .clientTerminates, .idle: break
        }
    }

    /// The test is over, by time or by what's been moved.
    private func end(_ control: ControlConnection) throws(TestFailure) {
        test.stopTimers()
        test.failure = test.shortfall
        test.stopWorkers(senders: true, receivers: false)
        // Of a number of bytes, every one is to be counted at the other end too.
        let isCounted = test.settings.byteCount > 0 || test.settings.blockCount > 0 || options.local.file != nil
        if isCounted { try test.flushStreams() }
        test.finishMeasuring()
        if isCounted, test.sends { try test.letReadersFinish() }
        test.state = .end
        try control.send(.end)
    }

    /// Cut short: tells what there is.
    private func finishEarly() {
        test.stopTimers()
        test.stopWorkers(senders: true, receivers: true)
        test.finishMeasuring()
        test.state = .displayingResults
        test.tell(.finished)
    }

    // MARK: Streams

    private func createStreams(isSender: Bool) throws(TestFailure) {
        for index in 0..<test.settings.streamCount {
            // With both directions, the receiving streams' ports come after the sending ones'.
            let first = isSender || test.settings.direction != .bidirectional ? 0 : test.settings.streamCount
            let localPort = options.end.port == 0 ? 0 : options.end.port + first + index
            let isDatagrams = test.settings.isDatagrams
            let (descriptor, _) = try Sockets.connect(to: addresses, options.end, localPort: localPort, isDatagrams: isDatagrams, test.settings, until: .none, signals, .streamConnecting)
            do throws(TestFailure) {
                if isDatagrams {
                    let own = test
                    try Sockets.prepareDatagrams(descriptor, &test.settings, isSender: isSender) { own.tell(.warning($0)) }
                    try greet(descriptor)
                } else {
                    try ControlConnection.writeCookie(test.cookie, to: descriptor, signals)
                }
            } catch {
                close(descriptor)
                throw error
            }
            try test.addStream(descriptor, isSender: isSender)
        }
    }

    /// Says hello, so that the server knows this socket's address, and waits for its answer.
    private func greet(_ descriptor: Int32) throws(TestFailure) {
        var greeting = DatagramGreeting.hello
        // Unsafe: `write` reads the number. Safe: it's told its size.
        guard unsafe write(descriptor, &greeting, 4) == 4 else { throw .system(.streamWrite) }
        let deadline = Deadline(after: Self.answerNanoseconds, from: now())
        // The answer can be overtaken: with the server sending, iperf3 looks at two datagrams more.
        var others = test.settings.direction == .forward ? 0 : 2
        while true {
            guard try signals.wait(descriptor, for: POLLIN, until: deadline) else { throw TestFailure(.streamRead, systemError: EAGAIN) }
            var answer: UInt32 = 0
            // Unsafe: `recv` writes the number. Safe: it's told its size, and drops the rest of a longer datagram.
            let count = unsafe recv(descriptor, &answer, 4, 0)
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count >= 0 else { throw .system(.streamRead) }
            if count == 4, answer == DatagramGreeting.answer || answer == DatagramGreeting.oldAnswer { return }
            guard others > 0 else { throw TestFailure(.streamRead) }
            others -= 1
        }
    }
}

/// The first datagrams of a stream. (Little-endian, as every machine iperf3 runs on writes them.)
enum DatagramGreeting {
    static let hello = UInt32(0x3637_3839).littleEndian, answer = UInt32(0x3938_3736).littleEndian
    /// What servers before 3.10 say, or expect.
    static let oldHello = UInt32(123_456_789).littleEndian, oldAnswer = UInt32(987_654_321).littleEndian
}

extension ControlConnection {
    /// A stream's first bytes: which test it belongs to.
    static func writeCookie(_ cookie: [UInt8], to descriptor: Int32, _ signals: SignalWatch) throws(TestFailure) {
        // Unsafe: `write` reads the array. Safe: it's told its size. (A new connection has room for 37 bytes.)
        guard cookie.withUnsafeBytes({ unsafe Darwin.write(descriptor, $0.baseAddress!, $0.count) }) == cookie.count else { throw .system(.sendingCookie) }
    }
}
