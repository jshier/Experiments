internal import Bytes
package import BytesJSON
internal import BytesSockets
internal import Darwin

/// Where a test is: a byte each end sends the other.
package enum TestState: Int8, Sendable {
    case start = 1, running = 2, end = 4, exchangingParameters = 9, creatingStreams = 10, serverTerminates = 11, clientTerminates = 12
    case exchangingResults = 13, displayingResults = 14, idle = 15, done = 16
    case accessDenied = -1, serverError = -2
}

/// The signals that end a test, as something to wait for.
package final class SignalWatch {
    private var queue: EventQueue?

    /// - Parameter signals: None for a test that signals don't concern, as when it's one of many in a process.
    package init(_ signals: [Int32] = []) {
        guard !signals.isEmpty else { return }
        queue = EventQueue()
        // (They end calls that block: a report to somebody who has stopped reading, above all.)
        for signal in signals { queue?.watchSignal(signal, interruptsCalls: true) }
    }

    /// Readable when a signal has come, until ``check()`` has told of it; -1 if none is watched.
    package var descriptor: Int32 {
        switch queue {
        case let .some(queue): queue.pollDescriptor
        case .none: -1
        }
    }

    /// Throws ``TestFailure/Code/interrupted`` if one has come.
    package func check() throws(TestFailure) {
        guard queue != nil else { return }
        for index in 0..<queue!.wait(until: Deadline(time: 0)) {
            if case let .signal(signal)? = queue!.event(at: index) { throw TestFailure(.interrupted, signal: signal) }
        }
    }

    /// Does what can take as long as it likes, and can't be told to stop: on a thread of its own, which is left behind when a signal comes first.
    func perform<Result: Sendable>(_ work: @escaping @Sendable () -> Result) throws(TestFailure) -> Result {
        guard queue != nil, let call = BlockingCall(work) else { return work() }
        _ = try wait(call.descriptor, for: POLLIN, until: .none)
        return call.takeResult()!
    }

    /// Waits until something can be done with a descriptor.
    ///
    /// - Returns: `false` when it's too late.
    /// - Throws: When a signal comes first.
    func wait(_ descriptor: Int32, for events: Int32, until deadline: Deadline) throws(TestFailure) -> Bool {
        while true {
            var descriptors = (pollfd(fd: descriptor, events: Int16(events), revents: 0), pollfd(fd: self.descriptor, events: Int16(POLLIN), revents: 0))
            let isTimeUp = !deadline.isNone && now() >= deadline.time
            // Unsafe: `poll` reads and writes an array of two. Safe: a pair of a type is that array. (A negative descriptor is passed over.)
            let count = withUnsafeMutableBytes(of: &descriptors) { unsafe poll($0.baseAddress!.assumingMemoryBound(to: pollfd.self), 2, isTimeUp ? 0 : deadline.pollTimeout) }
            if descriptors.1.revents != 0 { try check() }
            if count > 0, descriptors.0.revents != 0 { return true }
            if isTimeUp { return false }
        }
    }
}

/// The connection that a test is agreed on and ended over. It doesn't block; every wait has an end, and answers signals.
package final class ControlConnection {
    /// iperf3's: 36 characters and a zero.
    package static let cookieByteCount = 37
    /// A message that has begun must come whole in this time (iperf3's `Nread`).
    static let messageNanoseconds: UInt64 = 10_000_000_000
    package static let maximumParametersByteCount = 8192, maximumResultsByteCount = 64 << 20

    package let descriptor: Int32
    private let signals: SignalWatch
    private var isOpen = true

    package init(_ descriptor: Int32, _ signals: SignalWatch) {
        self.descriptor = descriptor
        self.signals = signals
        SocketOptions.setNonblocking(descriptor, true)
        SocketOptions.set(descriptor, IPPROTO_TCP, TCP_NODELAY, true)
        SocketOptions.set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, true)
    }

    deinit { close() }

    package func close() {
        guard isOpen else { return }
        isOpen = false
        Darwin.close(descriptor)
    }

    /// How long the other end is given to hear the last word, and how much it may still say.
    private static let farewellNanoseconds: UInt64 = 1_000_000_000, farewellByteCount = 1 << 20

    /// Says that nothing more comes, and waits a little for the other end to close: closing a connection with something unread in it throws away what was
    /// sent.
    ///
    /// - Throws: Only when a signal comes.
    package func finish() throws(TestFailure) {
        guard isOpen else { return }
        defer { close() }
        shutdown(descriptor, SHUT_WR)
        let deadline = Deadline(after: Self.farewellNanoseconds, from: now())
        var left = Self.farewellByteCount
        while left > 0, now() < deadline.time {
            do throws(TestFailure) {
                let bytes = try read(atMost: 16 << 10, deadline, .controlRead)
                guard !bytes.isEmpty else { return }
                left -= bytes.count
            } catch {
                guard error.code == .interrupted else { return }
                throw error
            }
        }
    }

    // MARK: Bytes

    /// - Returns: At least one byte; none at the connection's end, or when it's too late.
    private func read(atMost limit: Int, _ deadline: Deadline, _ code: TestFailure.Code) throws(TestFailure) -> [UInt8] {
        while true {
            var failure: Int32 = 0
            // Unsafe: `read` fills the array's room. Safe: it's told its size, and the array takes as many as came.
            let bytes = unsafe [UInt8](unsafeUninitializedCapacity: limit) { room, count in
                let result = unsafe Darwin.read(descriptor, room.baseAddress!, limit)
                if result < 0 { failure = errno }
                count = max(result, 0)
            }
            switch failure {
            case 0: return bytes
            case EINTR: continue
            case EAGAIN: guard try signals.wait(descriptor, for: POLLIN, until: deadline) else { return [] }
            default: throw TestFailure(code, systemError: failure)
            }
        }
    }

    /// Exactly `count` bytes, which are only as much memory as has come.
    ///
    /// - Throws: `code` if they don't come.
    package func read(_ count: Int, _ code: TestFailure.Code) throws(TestFailure) -> [UInt8] {
        let deadline = Deadline(after: Self.messageNanoseconds, from: now())
        var result = [UInt8]()
        while result.count < count {
            let bytes = try read(atMost: min(count - result.count, 64 << 10), deadline, code)
            guard !bytes.isEmpty else { throw TestFailure(code) }
            if result.isEmpty { result = bytes } else { result += bytes }
        }
        return result
    }

    package func write(_ bytes: [UInt8], _ code: TestFailure.Code) throws(TestFailure) {
        let deadline = Deadline(after: Self.messageNanoseconds, from: now())
        var written = 0
        while written < bytes.count {
            // Unsafe: `write` reads the array. Safe: it's told what's left of it.
            let count = bytes.withUnsafeBytes { unsafe Darwin.write(descriptor, $0.baseAddress! + written, $0.count - written) }
            if count >= 0 {
                written += count
            } else if errno == EAGAIN {
                guard try signals.wait(descriptor, for: POLLOUT, until: deadline) else { throw TestFailure(code, systemError: ETIMEDOUT) }
            } else if errno != EINTR {
                throw .system(code)
            }
        }
    }

    // MARK: Messages

    package func send(_ state: TestState) throws(TestFailure) { try write([UInt8(bitPattern: state.rawValue)], .sendingMessage) }

    /// The state the other end has sent, once the connection is readable; `nil` if it has closed it.
    package func readState() throws(TestFailure) -> TestState? {
        guard let byte = try read(atMost: 1, Deadline(after: Self.messageNanoseconds, from: now()), .receivingMessage).first else { return nil }
        guard let state = TestState(rawValue: Int8(bitPattern: byte)) else { throw TestFailure(.unknownMessage) }
        return state
    }

    /// Tells the client what went wrong, as well as can be.
    package func send(_ failure: TestFailure) {
        var bytes = [UInt8(bitPattern: TestState.serverError.rawValue)]
        for number in [failure.code.rawValue, failure.systemError] {
            for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: number >> shift)) }
        }
        try? write(bytes, .controlWrite)
    }

    /// Reads what follows ``TestState/serverError``.
    package func readFailure() throws(TestFailure) -> TestFailure {
        let bytes = try read(8, .controlRead)
        let numbers = (0..<2).map { index in Int32(bitPattern: bytes[4 * index..<4 * index + 4].reduce(0) { $0 << 8 | UInt32($1) }) }
        return TestFailure(TestFailure.Code(rawValue: numbers[0]), systemError: max(numbers[1], 0))
    }

    package func send(_ message: JSONValue, _ code: TestFailure.Code) throws(TestFailure) {
        var bytes: [UInt8] = [0, 0, 0, 0]
        bytes.append(message, style: .compact)
        let count = UInt32(bytes.count - 4)
        for index in 0..<4 { bytes[index] = UInt8(truncatingIfNeeded: count >> (24 - 8 * index)) }
        try write(bytes, code)
    }

    package func readMessage(atMost limit: Int, _ code: TestFailure.Code) throws(TestFailure) -> JSONValue {
        let count = try read(4, code).reduce(0) { $0 << 8 | Int($1) }
        guard 1...limit ~= count else { throw TestFailure(code) }
        let bytes = try read(count, code)
        do {
            // (cJSON takes text of any encoding, so what isn't UTF-8 is repaired, not refused.)
            return try JSONValue(json: bytes.span.bytes, maximumDepth: 32, invalidText: .repaired)
        } catch {
            throw TestFailure(code)
        }
    }

    /// A test's name, which its streams say too: 36 characters of base 32.
    package static func makeCookie() -> [UInt8] {
        let characters = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
        return (1..<cookieByteCount).map { _ in characters[Int(arc4random_uniform(32))] } + [0]
    }
}
