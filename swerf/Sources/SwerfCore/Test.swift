package import BytesJSON
internal import BytesSockets
internal import Darwin

/// What a test has to tell, as it happens, to whoever reports it.
package enum TestEvent {
    /// The server waits for a client.
    case listening
    /// The client has its control connection: ``Test/segmentByteCount`` is known, and what datagrams measure.
    case controlConnected
    /// Client and server have agreed on the test.
    case agreed
    case streamCreated(TestStream)
    case started
    case omissionEnded
    /// Every stream's ``TestStream/interval`` is new, and it's time for a report.
    case interval
    /// The server has the test's end, and its own results; the client's come next.
    case ended
    /// Both ends' results are there; or as much as there is, when a test is cut short.
    case finished
    case warning(String)
    case error(String)
    /// A message, for `--debug`: what iperf3 calls it, and what's in it.
    case message(String, JSONValue)
    /// The same, for a change of state.
    case stateChanged(TestState)
}

package protocol TestObserver: AnyObject {
    func test(_ test: Test, did event: TestEvent)
    /// `--get-server-output`: the server's report so far, as text or as JSON.
    func output(of test: Test) -> TestOutput?
}

package enum TestOutput {
    case text(String)
    case json(JSONValue)
}

/// How much of the machine the process used: percent of one core.
package struct ProcessorUse: Equatable, Sendable {
    package var total = 0.0, user = 0.0, system = 0.0

    package init() {}

    fileprivate struct Reading {
        let time = now()
        let user: Double, system: Double

        init() {
            var usage = rusage()
            // Unsafe: `getrusage` fills the structure. Safe: it's one of its own type.
            _ = unsafe getrusage(RUSAGE_SELF, &usage)
            func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) * 1e-6 }
            user = seconds(usage.ru_utime)
            system = seconds(usage.ru_stime)
        }
    }

    fileprivate init(from start: Reading, to end: Reading) {
        let seconds = Double(end.time &- start.time) * 1e-9
        guard seconds > 0 else { return }
        user = (end.user - start.user) / seconds * 100
        system = (end.system - start.system) / seconds * 100
        total = user + system
    }
}

/// What one end of a test does its own way, and the other needn't know.
package struct LocalOptions: Sendable {
    /// Seconds between reports; 0 for none.
    package var interval = 1.0
    /// How long a receiver waits for anything at all.
    package var receiveTimeout: UInt64 = 120_000_000_000
    /// `-F`: what's sent is read from it, or what's received written to it.
    package var file: String?
    /// How many threads each direction has; more than one only helps where a core can't keep up.
    package var threadCount = 1
    /// The most datagrams in one call; 1 spaces them evenly, at the price of a call and a wake-up for each.
    package var maximumBatch = 64

    package init() {}
}

/// One test, at either end: its streams, the threads that move their bytes, and what's been measured.
package final class Test {
    package let isClient: Bool
    package internal(set) var settings: TestSettings
    package let options: LocalOptions
    package let port: Int
    package internal(set) var streams: [TestStream] = []
    package internal(set) var state = TestState.idle { didSet { tell(.stateChanged(state)) } }
    package internal(set) var cookie: [UInt8] = []
    /// The control connection's segments, or 0.
    package internal(set) var segmentByteCount = 0
    /// Where the control connection leads.
    package internal(set) var peerAddress = "", peerPort = 0
    /// The host the client was given.
    package internal(set) var peerName = ""
    /// Whether the datagrams' size is the path's, measured.
    package internal(set) var hasMeasuredBlocks = false
    /// Whether the other end's results are here.
    package private(set) var hasResults = false
    /// The buffers the sockets have.
    package internal(set) var sendBufferByteCount = 0, receiveBufferByteCount = 0
    package internal(set) var isOmitting = false
    package internal(set) var processorUse = ProcessorUse(), remoteProcessorUse = ProcessorUse()
    /// Whether the sending end knows how often it sent again: this one, and with both directions the other.
    package internal(set) var sendersCountRetransmits = false, remoteCountsRetransmits = false
    package internal(set) var congestionUsed: String?, remoteCongestionUsed: String?
    package internal(set) var serverOutput: TestOutput?
    /// Why the client's test is over without what was asked for having been moved; it has results nonetheless.
    package internal(set) var failure: TestFailure?

    let signals: SignalWatch
    var queue: EventQueue
    var control: ControlConnection?
    private weak var observer: any TestObserver?

    private var sending: TransferControl?, receiving: TransferControl?
    private var workers: [(worker: TransferWorker, isSender: Bool)] = []
    /// Descriptors that a thread which didn't end may still use.
    private var hasStrayWorker = false
    private var processorStart: ProcessorUse.Reading?

    // When what's next is due; `.max` for never.
    private var intervalBase: UInt64 = 0
    private var intervalDue = UInt64.max, omissionDue = UInt64.max, progressDue = UInt64.max
    var endDue = UInt64.max
    private var lastProgress: UInt64 = 0, lastProgressByteCount = -1
    /// Whether this end was seen to have nothing left to send, once nothing more could come.
    private var hasFinishedSending = false

    init(_ settings: TestSettings, _ options: LocalOptions, isClient: Bool, port: Int, _ signals: SignalWatch, _ observer: any TestObserver?) throws(TestFailure) {
        guard let queue = EventQueue() else { throw .system(.testInitialization) }
        self.queue = queue
        self.settings = settings
        self.options = options
        self.isClient = isClient
        self.port = port
        self.signals = signals
        self.observer = observer
        if signals.descriptor >= 0 { self.queue.watchReading(signals.descriptor, true) }
    }

    deinit { cleanUp() }

    func tell(_ event: TestEvent) { observer?.test(self, did: event) }

    /// Whether this end has streams that send, or that receive.
    package var sends: Bool { settings.direction == .bidirectional || (settings.direction == .forward) == isClient }
    package var receives: Bool { settings.direction == .bidirectional || (settings.direction == .reverse) == isClient }

    // MARK: Streams

    func addStream(_ descriptor: Int32, isSender: Bool) throws(TestFailure) {
        var file: Int32 = -1
        do throws(TestFailure) {
            if let path = options.file { file = try Self.open(path, isSender: isSender, signals) }
            if !Sockets.setPacing(descriptor, settings.pacingRate) { tell(.warning("Unable to set socket pacing")) }
            if settings.isDatagrams, settings.doesNotFragment { try Sockets.setDontFragment(descriptor) }
        } catch {
            close(descriptor)
            if file >= 0 { close(file) }
            throw error
        }
        if streams.isEmpty {
            sendBufferByteCount = Int(SocketOptions.value(descriptor, SOL_SOCKET, SO_SNDBUF) ?? 0)
            receiveBufferByteCount = Int(SocketOptions.value(descriptor, SOL_SOCKET, SO_RCVBUF) ?? 0)
        }
        let stream = TestStream(descriptor, id: streams.isEmpty ? 1 : streams.count + 2, isSender: isSender, file: file)
        streams.append(stream)
        tell(.streamCreated(stream))
    }

    private static func open(_ path: String, isSender: Bool, _ signals: SignalWatch) throws(TestFailure) -> Int32 {
        func open() -> (Int32, error: Int32) {
            // Unsafe: `open` reads the path. Safe: a string is passed with the zero after it.
            let file = unsafe Darwin.open(path, isSender ? O_RDONLY | O_CLOEXEC : O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
            return (file, errno)
        }
        var status = stat()
        // Unsafe: `stat` reads the path, and fills the structure. Safe: as above; and it's the type it takes.
        let isPipe = unsafe stat(path, &status) == 0 && status.st_mode & S_IFMT == S_IFIFO
        // (A named pipe opens when somebody opens its other end.)
        let (file, error) = isPipe ? try signals.perform(open) : open()
        guard file >= 0 else { throw TestFailure(.file, systemError: error) }
        // One that nobody reads mustn't keep the thread that writes to it. (Not for what may be the terminal, which would stay so for others.)
        if isPipe, !isSender { _ = fcntl(file, F_SETFL, fcntl(file, F_GETFL) | O_NONBLOCK) }
        return file
    }

    // MARK: Running

    /// The test begins: times count from here.
    func begin() {
        processorStart = ProcessorUse.Reading()
        let time = now()
        for stream in streams { stream.begin(at: time) }
        sendersCountRetransmits = sends && !settings.isDatagrams
        tell(.started)
        scheduleInterval(after: time)
        if settings.omission > 0 {
            isOmitting = true
            omissionDue = time &+ UInt64(settings.omission) * 1_000_000_000
        }
        lastProgress = time
        progressDue = receives ? time &+ min(options.receiveTimeout, 1_000_000_000) : .max
    }

    /// Starts the threads.
    func startWorkers() throws(TestFailure) {
        var plan = TransferPlan()
        plan.isDatagrams = settings.isDatagrams
        plan.blockByteCount = settings.blockByteCount
        plan.gathersBlocks = settings.blockByteCount == TestSettings.defaultBlockByteCount
        plan.rate = settings.rate
        plan.burst = settings.burst
        plan.uses64BitCounters = settings.uses64BitCounters
        plan.repeatsPayload = settings.repeatsPayload
        plan.isZeroCopy = settings.isZeroCopy
        plan.start = streams.first?.fixedStart ?? 0
        plan.maximumBatch = options.maximumBatch
        plan.windowByteCount = settings.hasOwnWindow ? 0 : settings.windowByteCount
        plan.keepsStreamsOpen = !isClient
        func threadCount(_ streams: [TestStream]) -> Int { max(min(options.threadCount, streams.count), 1) }
        let senders = streams.filter(\.isSender), receivers = streams.filter { !$0.isSender }
        if !senders.isEmpty { sending = TransferControl(waking: queue.waker, workerCount: threadCount(senders)) }
        if !receivers.isEmpty { receiving = TransferControl(waking: queue.waker, workerCount: threadCount(receivers)) }
        // Once, before any thread runs: what one has taken already would be given out again.
        if !isOmitting { setGoal(afterOmission: false) }
        for (own, sends, control) in [(senders, true, sending), (receivers, false, receiving)] {
            guard let control else { continue }
            let count = threadCount(own)
            for index in 0..<count {
                let part = stride(from: index, to: own.count, by: count).map { TransferStream(descriptor: own[$0].descriptor, file: own[$0].file, counters: own[$0].counters) }
                guard let worker = TransferWorker(part, sends: sends, plan, control), worker.start() else { throw .system(.threadCreation) }
                workers.append((worker, sends))
            }
        }
    }

    /// The blocks that `-n` and `-k` make; `nil` without them. (Rounded up: only whole ones are sent.)
    private var blockGoal: Int? {
        if settings.byteCount > 0 { return (settings.byteCount - 1) / settings.blockByteCount + 1 }
        return settings.blockCount > 0 ? settings.blockCount : nil
    }

    /// The bytes that they are.
    private var byteGoal: Int? {
        guard settings.byteCount == 0 else { return settings.byteCount }
        return blockGoal.map { count in
            let (result, overflows) = count.multipliedReportingOverflow(by: settings.blockByteCount)
            return overflows ? Int.max - 1 : result
        }
    }

    /// Whether this end sends no more than `-n` or `-k` says.
    ///
    /// A server's goes on until it's told where the client would wait for ever: for datagrams that got lost, or for what was sent before the client's omitted part
    /// was over, and the server's already was.
    private var keepsSendGoal: Bool { isClient || (!settings.isDatagrams && settings.omission == 0) }

    /// `-n` and `-k`: when that has come is the client's to say.
    private func setGoal(afterOmission: Bool) {
        let blocks = keepsSendGoal ? blockGoal : nil, bytes = isClient ? byteGoal : nil
        sending?.begin(sending: blocks, receiving: nil, afterOmission: afterOmission)
        receiving?.begin(sending: nil, receiving: bytes, afterOmission: afterOmission)
    }

    /// Whether the test is about so much, and not only so long.
    private var hasGoal: Bool { blockGoal != nil || options.file != nil }

    /// Whether as much was sent and received as the test is about, or no more can be. (Not while what's moved doesn't count.)
    ///
    /// Both ways, both: iperf3's rule is either, but it looks so seldom that the other is done as well.
    var hasReachedGoal: Bool { !isOmitting && hasGoal && (sending?.isDone ?? true) && hasReceivedAll }

    /// Whether what's to be received has been, or won't be: what a broken stream had under way is lost, and nobody sends it again. (Only `-n` and `-k` say how much
    /// that is: a file that's written takes what comes, for as long as the test goes on.)
    private var hasReceivedAll: Bool {
        guard let receiving else { return true }
        return blockGoal != nil && (receiving.isDone || streams.contains { !$0.isSender && $0.counters.failure != 0 })
    }

    /// Why less was moved than `-n` or `-k` says, once ``hasReachedGoal`` is true: a stream broke, or all that were to bring it have ended. `nil` if it wasn't less.
    var shortfall: TestFailure? {
        guard blockGoal != nil else { return nil }
        func failure(ofSenders: Bool) -> Int32 { streams.first { $0.isSender == ofSenders && $0.counters.failure != 0 }?.counters.failure ?? 0 }
        if receiving?.isShort == true {
            let error = failure(ofSenders: false)
            return error == 0 ? TestFailure(.streamClosed) : TestFailure(.streamRead, systemError: error)
        }
        // (A file that's at its end is all there is to send.)
        let error = failure(ofSenders: true)
        return error != 0 && sending?.isShort == true ? TestFailure(.streamWrite, systemError: error) : nil
    }

    private var toldFailures: Set<Int> = []

    /// Says which streams have broken. (The others go on, and the test takes the time it was given.)
    func tellFailures() {
        for stream in streams where stream.counters.failure != 0 && toldFailures.insert(stream.id).inserted {
            tell(.warning("stream \(stream.descriptor) failed: \(TestFailure.describe(stream.counters.failure))"))
        }
    }

    /// When ``serveTimers()`` has something to do next.
    var nextDue: UInt64 { min(intervalDue, omissionDue, progressDue, endDue) }

    /// Does what's due.
    ///
    /// - Throws: ``TestFailure/Code/nothingReceived`` when nothing has come for too long.
    /// - Returns: Whether an interval was measured, and how much it moved in both directions.
    func serveTimers() throws(TestFailure) -> Int? {
        let time = now()
        var moved: Int?
        if time >= intervalDue {
            moved = measure(at: time)
            tell(.interval)
            // From when it was due, so that they don't drift.
            scheduleInterval(after: intervalBase, notBefore: time)
        }
        if time >= omissionDue {
            omissionDue = .max
            isOmitting = false
            setGoal(afterOmission: true)
            for stream in streams { stream.restart(at: time, restartCount(stream), countsRetransmits: sendersCountRetransmits) }
            tell(.omissionEnded)
            scheduleInterval(after: time)
        }
        // Once it's all there, or every stream has ended, nothing more is to come while this end still sends: the timeout counts from the end of that.
        if progressDue != .max, receiving?.isDone == true, let sending, !hasFinishedSending {
            hasFinishedSending = sending.isDone
            lastProgress = time
            progressDue = time &+ min(options.receiveTimeout, 1_000_000_000)
        }
        if time >= progressDue {
            let byteCount = streams.reduce(0) { $1.isSender ? $0 : $0 + $1.counters.byteCount }
            if byteCount != lastProgressByteCount { (lastProgress, lastProgressByteCount) = (time, byteCount) }
            guard time &- lastProgress < options.receiveTimeout else { throw TestFailure(.nothingReceived) }
            progressDue = time &+ min(options.receiveTimeout &- (time &- lastProgress), 1_000_000_000)
        }
        return moved
    }

    /// Sets when the next interval ends.
    ///
    /// At the server, one that ends with the test waits a little for the client to say so: else a moment's bytes would be an interval of their own.
    private func scheduleInterval(after base: UInt64, notBefore time: UInt64 = 0) {
        guard options.interval > 0 else { return }
        let interval = UInt64(options.interval * 1e9)
        intervalBase = Self.intervalEnd(after: base, every: interval, notBefore: time)
        intervalDue = intervalBase
        guard !isClient, settings.duration > 0 else { return }
        let end = streams[0].fixedStart &+ UInt64(settings.omission + settings.duration) * 1_000_000_000, wait = interval / 10
        if intervalBase &+ wait > end, intervalBase < end &+ wait { intervalDue = end &+ wait }
    }

    /// The next interval's end: the first that's still to come, those that a stall has missed being left out.
    ///
    /// - Parameters:
    ///   - base: The last one's, or the beginning.
    ///   - time: Now.
    package static func intervalEnd(after base: UInt64, every interval: UInt64, notBefore time: UInt64) -> UInt64 {
        let next = base &+ interval
        guard next <= time, interval > 0 else { return next }
        return base &+ ((time &- base) / interval &+ 1) &* interval
    }

    private func restartCount(_ stream: TestStream) -> UInt32 { (stream.isSender ? sending : receiving)?.restartCount ?? 0 }

    @discardableResult
    func measure(at time: UInt64) -> Int {
        streams.reduce(0) { sum, stream in
            sum + stream.measure(at: time, restartCount(stream), isOmitted: isOmitting, isDatagrams: settings.isDatagrams, countsRetransmits: sendersCountRetransmits)
        }
    }

    // MARK: Ending

    /// Stops the threads of one direction, or both, and waits for their end.
    func stopWorkers(senders: Bool, receivers: Bool) {
        if senders { sending?.stop() }
        if receivers { receiving?.stop() }
        let stopping = workers.filter { $0.isSender ? senders : receivers }
        for (worker, _) in stopping { worker.wake() }
        let deadline = Deadline(after: 5_000_000_000, from: now())
        for (worker, _) in stopping where !worker.join(until: deadline) && !hasStrayWorker {
            hasStrayWorker = true
            // It may still use what's this test's: the descriptors, whose numbers mustn't become others', and the queue it wakes.
            _ = unsafe Unmanaged.passRetained(self)
        }
        workers.removeAll { $0.isSender ? senders : receivers }
    }

    /// Nothing is due any more.
    func stopTimers() {
        (intervalDue, omissionDue, progressDue, endDue) = (.max, .max, .max, .max)
    }

    /// The last measurement: what's counted after it belongs to no test.
    func finishMeasuring(at time: UInt64 = now()) {
        if let processorStart { processorUse = ProcessorUse(from: processorStart, to: ProcessorUse.Reading()) }
        for stream in streams { stream.freeze(restartCount(stream)) }
        // So many bytes are over with the last of them, not when the other end says so. (Intervals that were told since have been.)
        guard !isClient, !sends, settings.byteCount > 0 || settings.blockCount > 0, let first = streams.first, let last = streams.map(\.counters.lastTime).max(),
              last > first.start, last < time
        else {
            measure(at: time)
            return
        }
        measure(at: max(last, first.end))
        for stream in streams { stream.endEarlier(at: last) }
    }

    /// Waits until the other end's system has everything the client sent.
    func flushStreams() throws(TestFailure) {
        guard !settings.isDatagrams else { return }
        let sending = streams.filter(\.isSender)
        for stream in sending { shutdown(stream.descriptor, SHUT_WR) }
        // Their last acknowledgements leave nothing to wait for with `kevent`: asked again, and seldom more than once.
        var least = Int.max, deadline = UInt64.max
        while true {
            let left = sending.reduce(0) { $0 + Int(SocketOptions.value($1.descriptor, SOL_SOCKET, SO_NWRITE) ?? 0) }, time = now()
            guard left > 0, time < deadline else { return }
            // (A slow link takes as long as it needs, but not one where nothing moves.)
            if left < least { (least, deadline) = (left, time &+ 10_000_000_000) }
            _ = try signals.wait(-1, for: 0, until: Deadline(time: time &+ 200_000))
        }
    }

    /// Waits for the other end's program to read what its system has.
    ///
    /// swerf reads all of it when it hears of the end, but iperf3 stops, and drops the rest: 400 KB of a file. Nothing tells when it has read it. (iperf3's
    /// own client gives it up to a second, by finding its end only when its next timer is due.)
    func letReadersFinish() throws(TestFailure) {
        guard !settings.isDatagrams else { return }
        // (If the server has something to say, which it wouldn't before it heard of the end, it's over.)
        _ = try signals.wait(control?.descriptor ?? -1, for: POLLIN, until: Deadline(after: 100_000_000, from: now()))
    }

    func closeStreams() {
        for stream in streams where !isClosed && !hasStrayWorker {
            close(stream.descriptor)
            if stream.file >= 0 { close(stream.file) }
        }
        isClosed = true
    }

    private var isClosed = false

    /// Ends whatever goes on.
    func cleanUp() {
        stopTimers()
        stopWorkers(senders: true, receivers: true)
        closeStreams()
        control?.close()
    }

    // MARK: Results

    /// This end's results, in iperf3's order.
    func results() -> JSONValue {
        var object: JSONObject = [
            "cpu_util_total": .double(processorUse.total), "cpu_util_user": .double(processorUse.user), "cpu_util_system": .double(processorUse.system),
            "sender_has_retransmits": .integer(!sends ? -1 : sendersCountRetransmits ? 1 : 0),
        ]
        if !isClient, settings.getsServerOutput {
            switch observer?.output(of: self) {
            case let .text(text): object.append("server_output_text", .string(text))
            case let .json(value): object.append("server_output_json", value)
            case nil: break
            }
        }
        object.append("streams", .array(streams.map { stream in
            [
                "id": .integer(Int64(stream.id)),
                "bytes": .integer(Int64(stream.isSender ? stream.sentByteCount : stream.receivedByteCount)),
                "retransmits": .integer(stream.isSender && sendersCountRetransmits ? Int64(stream.retransmitCount) : -1),
                "jitter": .double(stream.jitter),
                "errors": .integer(Int64(stream.errorCount)),
                "omitted_errors": .integer(Int64(stream.omittedErrorCount)),
                "packets": .integer(Int64(stream.packetCount)),
                "omitted_packets": .integer(Int64(stream.omittedPacketCount)),
                "start_time": 0,
                "end_time": .double(stream.seconds),
            ]
        }))
        return .object(object)
    }

    /// Takes in the other end's.
    func takeResults(_ value: JSONValue) throws(TestFailure) {
        guard let total = value["cpu_util_total"]?.number, let user = value["cpu_util_user"]?.number, let system = value["cpu_util_system"]?.number,
              let countsRetransmits = value["sender_has_retransmits"]?.wholeNumber, let items = value["streams"]?.array
        else { throw TestFailure(.receivingResults) }
        (remoteProcessorUse.total, remoteProcessorUse.user, remoteProcessorUse.system) = (total, user, system)
        if !sends { sendersCountRetransmits = countsRetransmits == 1 } else if receives { remoteCountsRetransmits = countsRetransmits == 1 }
        for item in items {
            guard let id = item["id"]?.wholeNumber, let byteCount = item["bytes"]?.wholeNumber, let retransmitCount = item["retransmits"]?.wholeNumber, let jitter = item["jitter"]?.number,
                  let errorCount = item["errors"]?.wholeNumber, let packetCount = item["packets"]?.wholeNumber
            else { throw TestFailure(.receivingResults) }
            let omittedErrorCount = item["omitted_errors"]?.wholeNumber, omittedPacketCount = item["omitted_packets"]?.wholeNumber
            guard (omittedErrorCount == nil) == (omittedPacketCount == nil) else { throw TestFailure(.receivingResults) }
            guard let stream = streams.first(where: { $0.id == id }) else { throw TestFailure(.streamID) }
            // (What's computed with these mustn't overflow, whatever the other end says.)
            func bounded(_ value: Int64) -> Int { Int(max(min(value, 1 << 54), -(1 << 54))) }
            let start = item["start_time"]?.number, end = item["end_time"]?.number, seconds = start.flatMap { start in end.map { $0 - start } } ?? 0
            stream.peerPacketCount = bounded(packetCount)
            if stream.isSender {
                stream.receivedByteCount = bounded(byteCount)
                stream.jitter = jitter
                stream.errorCount = bounded(errorCount)
                stream.receiverSeconds = seconds
                if let omittedErrorCount, let omittedPacketCount {
                    stream.omittedErrorCount = bounded(omittedErrorCount)
                    stream.peerOmittedPacketCount = bounded(omittedPacketCount)
                } else {
                    // An older one says nothing about them: -1 is for not known.
                    stream.peerOmittedPacketCount = stream.omittedPacketCount
                    stream.omittedErrorCount = stream.omittedPacketCount == 0 ? stream.errorCount : stream.errorCount > 0 ? -1 : 0
                }
            } else {
                stream.sentByteCount = bounded(byteCount)
                stream.retransmitCount = bounded(retransmitCount)
                stream.senderSeconds = seconds
                stream.peerOmittedPacketCount = omittedPacketCount.map(bounded) ?? stream.peerPacketCount
            }
        }
        remoteCongestionUsed = value["congestion_used"]?.string
        hasResults = true
        if isClient, settings.getsServerOutput {
            if let output = value["server_output_json"] { serverOutput = .json(output) } else if let text = value["server_output_text"]?.string { serverOutput = .text(text) }
        }
    }
}
