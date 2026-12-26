import BytesSockets
import Darwin
import SwerfCore
import Synchronization
import Testing

/// (Swift Testing has a `Test` too.)
typealias Tested = SwerfCore.Test

/// Writes down what a test tells.
final class Recorder: TestObserver, @unchecked Sendable {
    /// A stream when the test was over.
    struct Stream: Equatable {
        var id = 0, isSender = false
        var sent = 0, received = 0, errors = 0, packets = 0, peerPackets = 0, omittedBytes = 0, omittedPackets = 0
        var seconds = 0.0, jitter = 0.0, fileByteCount: Int?
    }

    struct Interval { var isOmitted = false, seconds = 0.0, byteCount = 0 }

    /// What's said when, without the numbers.
    private(set) var names: [String] = []
    private(set) var messages: [String] = [], warnings: [String] = []
    private(set) var streams: [Stream] = []
    private(set) var intervals: [Interval] = []
    private(set) var settings = TestSettings()
    private(set) var output: TestOutput?
    private(set) var hasResults = false
    /// The files' sizes, as they were when the test ended.
    private(set) var fileByteCounts: [Int?] = []
    private(set) var processorUse = ProcessorUse()
    /// What the server is to say for `--get-server-output`.
    var ownOutput: TestOutput?
    /// Called for every event and every warning, on the test's thread, before it goes on.
    var onEvent: ((String, Tested) -> Void)?

    private func add(_ name: String, _ test: Tested) {
        names.append(name)
        onEvent?(name, test)
    }

    func output(of _: Tested) -> TestOutput? { ownOutput }

    func test(_ test: Tested, did event: TestEvent) {
        switch event {
        case .listening: add("listening", test)
        case .controlConnected: add("connected", test)
        case .agreed: add("agreed", test)
        case .streamCreated: add("stream", test)
        case .started: add("started", test)
        case .omissionEnded: add("omission ended", test)
        case .interval:
            let first = test.streams[0].interval
            intervals.append(Interval(isOmitted: first.isOmitted, seconds: first.seconds, byteCount: test.streams.reduce(0) { $0 + $1.interval.byteCount }))
            add("interval", test)
        case .ended:
            // (Where a server reports: the files are closed by the end of it all.)
            fileByteCounts = test.streams.map(\.fileByteCount)
            add("ended", test)
        case .finished:
            settings = test.settings
            output = test.serverOutput
            hasResults = test.hasResults
            processorUse = test.processorUse
            streams = test.streams.map { stream in
                Stream(
                    id: stream.id, isSender: stream.isSender, sent: stream.sentByteCount, received: stream.receivedByteCount, errors: stream.errorCount, packets: stream.packetCount,
                    peerPackets: stream.peerPacketCount, omittedBytes: stream.omittedByteCount, omittedPackets: stream.omittedPacketCount, seconds: stream.seconds, jitter: stream.jitter,
                    fileByteCount: stream.fileByteCount
                )
            }
            add("finished", test)
        case let .warning(text):
            warnings.append(text)
            onEvent?("warning", test)
        case let .error(text): messages.append(text)
        case .message, .stateChanged: break
        }
    }

    var sent: Int { streams.reduce(0) { $0 + $1.sent } }
    var received: Int { streams.reduce(0) { $0 + $1.received } }
}

/// A server on a thread of its own, with a free port.
final class RunningServer: @unchecked Sendable {
    let port: Int
    private(set) var recorders: [Recorder] = []
    private(set) var results: [Result<Server.Outcome, TestFailure>] = []
    private var thread: JoinableThread?

    /// - Parameters:
    ///   - testCount: After so many tests it ends.
    ///   - prepare: Changes each test's recorder before it's served.
    init(
        tests testCount: Int = 1, _ change: (inout ServerOptions) -> Void = { _ in }, authorize: ((String?, Tested) -> Bool)? = nil, prepare: @escaping (Recorder, Int) -> Void = { _, _ in }
    ) throws {
        var options = ServerOptions()
        options.port = 0
        options.end.host = "127.0.0.1"
        options.local.interval = 0
        change(&options)
        // (The observer is held weakly.)
        let relay = Relay(), server = Server(options, relay, authorize: authorize)
        try server.listen()
        port = server.port
        nonisolated(unsafe) let body = { [self] in
            for index in 0..<testCount {
                let recorder = Recorder()
                recorders.append(recorder)
                prepare(recorder, index)
                relay.target = recorder
                do throws(TestFailure) { try results.append(.success(server.runTest())) } catch { results.append(.failure(error)) }
            }
            server.stopListening()
            withExtendedLifetime(relay) {}
        }
        thread = JoinableThread(body)
    }

    private final class Relay: TestObserver {
        var target: Recorder?
        func test(_ test: Tested, did event: TestEvent) { target?.test(test, did: event) }
        func output(of test: Tested) -> TestOutput? { target?.output(of: test) }
    }

    /// Waits for its end.
    func finish() {
        let thread = thread.take()
        thread?.join()
    }
}

/// Runs a client against a port.
func runClient(_ port: Int, _ settings: TestSettings, _ recorder: Recorder, token: String? = nil, _ change: (inout ClientOptions) -> Void = { _ in }) throws(TestFailure) {
    var options = ClientOptions()
    options.host = "127.0.0.1"
    options.port = port
    options.local.interval = 0
    change(&options)
    var makeToken: (() throws(TestFailure) -> String)?
    if let token { makeToken = { () throws(TestFailure) in token } }
    try Client(options, settings, recorder, makeToken: makeToken).run()
}

/// The failure of something that must fail.
func failure(sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws(TestFailure) -> Void) -> TestFailure {
    do throws(TestFailure) {
        try body()
        Issue.record("no failure", sourceLocation: sourceLocation)
        return TestFailure(.none)
    } catch { return error }
}
