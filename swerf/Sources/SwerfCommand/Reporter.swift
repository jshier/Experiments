internal import BytesJSON
internal import BytesSockets
internal import Darwin
package import SwerfCore

/// Tells of a test as it goes: in words or as JSON, as the options have it.
package final class Reporter: TestObserver {
    package let output: Output
    private let options: ReportOptions
    private var text: TextReport, json: JSONReport?
    /// The current test, or the last.
    private var test: Test?
    private var hasSummary = false
    private var state = TestState?.none
    /// How many times a server has said that it's listening.
    private var listeningCount = 0
    /// Set when a server listens again after nobody came: that's not told.
    package var isIdle = false

    package init(_ output: Output, _ options: ReportOptions) {
        self.output = output
        self.options = options
        text = TextReport(output, options)
    }

    package var isJSON: Bool { json != nil }

    static func timeText(_ seconds: Int) -> String { Numbers.time(seconds, "%a, %d %b %Y %H:%M:%S %Z", isUTC: true) }

    /// Before a client connects, or a server listens.
    private func begin() {
        hasSummary = false
        text = TextReport(output, options)
        output.kept = nil
        if options.json != nil { json = JSONReport(options) } else if options.isVerbose {
            output.report(SwerfTool.version)
            output.report(SwerfTool.system)
        }
    }

    /// What a client has to say before it connects.
    package func beginClient(_ title: String?) {
        output.title = title
        begin()
        output.flush()
    }

    /// The end of a test: its JSON, all at once.
    ///
    /// - Parameter error: What went wrong, if something did.
    package func finish(error: String? = nil) {
        guard json != nil else { return output.flush() }
        if let error { json!.setError(error) }
        if options.json != .whole {
            if let error = json!.errorValue { event("error", error) }
            switch test?.serverOutput {
            case let .json(value): event("server_output_json", value)
            case let .text(text): event("server_output_text", .string(text))
            case nil: break
            }
            event("end", json!.endValue)
        }
        if options.json != .stream { output.write(json!.value(test), .indented) }
        json = nil
        output.flush()
    }

    private func event(_ name: String, _ value: JSONValue) {
        output.write(["event": .string(name), "data": value], .compact)
        output.flush()
    }

    package func output(of test: Test) -> TestOutput? {
        if let json { return .json(json.value(nil)) }
        return output.kept.map(TestOutput.text)
    }

    package func test(_ test: Test, did event: TestEvent) {
        switch event {
        case .listening: listen(test)
        case .controlConnected: connected(test)
        case .agreed: agreed(test)
        case let .streamCreated(stream):
            if json != nil { json!.connected(stream) } else {
                output.report("[\(Numbers.padded(Int(stream.descriptor), width: 3))] local \(stream.localAddress) port \(stream.localPort) connected to \(stream.remoteAddress) port \(stream.remotePort)")
            }
        case .started: started(test)
        case .omissionEnded:
            if options.isVerbose, json == nil, test.options.interval == 0 { output.report("Finished omit period, starting real test") }
        case .interval: reportInterval(test)
        case .ended: summarize(test)
        case .finished:
            if !hasSummary { summarize(test) }
            if test.isClient, test.state == .displayingResults, test.hasResults, json == nil {
                output.report("")
                output.report("swerf Done.")
            }
        case let .warning(text): output.warning(text)
        case let .error(text): if json != nil { json!.setError(text) } else { output.error(text) }
        case let .message(name, value):
            guard options.debugLevel > 0 else { return }
            output.write("\(name):")
            output.write(value, .indented)
        case let .stateChanged(new):
            guard options.debugLevel >= 3 else { return state = new }
            output.report("State change: State set to \(new.text) (from \(state?.text ?? "0-Test reset"))")
            state = new
        }
        output.flush()
    }

    private func listen(_ test: Test) {
        self.test = nil
        state = nil
        begin()
        guard json == nil, !isIdle || options.debugLevel > 0 else { return }
        if !isIdle { listeningCount += 1 }
        output.report("-----------------------------------------------------------")
        output.report("Server listening on \(test.port) (test #\(listeningCount))")
        output.report("-----------------------------------------------------------")
    }

    private func connected(_ test: Test) {
        self.test = test
        guard options.isVerbose else { return }
        output.write("Control connection MSS \(test.segmentByteCount)")
        if test.hasMeasuredBlocks { output.write("Setting UDP block size to \(test.settings.blockByteCount)") }
    }

    private func agreed(_ test: Test) {
        self.test = test
        let settings = test.settings
        if !test.isClient, settings.getsServerOutput, json == nil { output.kept = "" }
        var time = timeval()
        // Unsafe: `gettimeofday` fills the structure. Safe: it's the type it takes.
        _ = unsafe gettimeofday(&time, nil)
        guard json == nil else { return json!.agreed(test, milliseconds: time.tv_sec * 1000 + Int(time.tv_usec) / 1000) }
        if options.isVerbose { output.report("Time: \(Self.timeText(time.tv_sec))") }
        if test.isClient {
            output.report("Connecting to host \(test.peerName), port \(test.port)")
            if settings.direction == .reverse { output.report("Reverse mode, remote host \(test.peerName) is sending") }
        } else {
            output.report("Accepted connection from \(test.plainPeerAddress), port \(test.peerPort)")
        }
        guard options.isVerbose else { return }
        output.report("      Cookie: \(test.cookieText)")
        if !settings.isDatagrams { output.report("      TCP MSS: \(settings.segmentByteCount > 0 ? "\(settings.segmentByteCount)" : "\(test.segmentByteCount) (default)")") }
        if settings.rate > 0 { output.report("      Target Bitrate: \(settings.rate)") }
    }

    private func started(_ test: Test) {
        guard json == nil else {
            let start = json!.started(test)
            if options.json != .whole { event("start", start) }
            return
        }
        guard options.isVerbose else { return }
        let settings = test.settings
        let length = settings.byteCount > 0 ? "\(settings.byteCount) bytes to send" : settings.blockCount > 0 ? "\(settings.blockCount) blocks to send" : "\(settings.duration) second test"
        output.report(
            "Starting Test: protocol: \(settings.isDatagrams ? "UDP" : "TCP"), \(settings.streamCount) streams, \(settings.blockByteCount) byte blocks, omitting \(settings.omission) seconds, \(length), tos \(settings.trafficClass)"
        )
    }

    private func reportInterval(_ test: Test) {
        if json == nil { return text.reportInterval(test) }
        if let interval = json!.interval(test), options.json != .whole { event("interval", interval) }
    }

    /// The last interval, and the results.
    private func summarize(_ test: Test) {
        self.test = test
        hasSummary = true
        reportInterval(test)
        if json == nil { text.reportSummary(test) } else { json!.summarize(test) }
    }
}

extension Test {
    var cookieText: String { String(decoding: cookie.prefix { $0 != 0 }, as: UTF8.self) }

    var plainPeerAddress: String { TestStream.plain(peerAddress) }
}

private extension TestState {
    var text: String {
        let name = switch self {
        case .start: "TEST_START - starting a new test"
        case .running: "TEST_RUNNING"
        case .end: "TEST_END"
        case .exchangingParameters: "PARAM_EXCHANGE - Client to Server Parameters Exchange"
        case .creatingStreams: "CREATE_STREAMS"
        case .serverTerminates: "SERVER_TERMINATE"
        case .clientTerminates: "CLIENT_TERMINATE"
        case .exchangingResults: "EXCHANGE_RESULTS"
        case .displayingResults: "DISPLAY_RESULTS"
        case .idle: "IPERF_START - waiting for a new test"
        case .done: "IPERF_DONE"
        case .accessDenied: "ACCESS_DENIED - Server is busy"
        case .serverError: "SERVER_ERROR"
        }
        return "\(rawValue)-\(name)"
    }
}
