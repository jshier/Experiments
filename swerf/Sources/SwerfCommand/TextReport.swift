internal import BytesJSON
internal import SwerfCore

/// Reports as lines, laid out as iperf3's: scripts read them.
struct TextReport {
    private static let separator = "- - - - - - - - - - - - - - - - - - - - - - - - -"
    private static let omitted = "(omitted)"

    let output: Output
    let options: ReportOptions
    /// Whether the header has been written.
    private var hasHeader = false

    init(_ output: Output, _ options: ReportOptions) {
        self.output = output
        self.options = options
    }

    // MARK: Intervals

    mutating func reportInterval(_ test: Test) {
        guard let sums = test.intervalSums else { return }
        if !hasHeader {
            output.report(header(test, isDatagramSender: test.sends && !test.receives, hasWindow: true, countsRetransmits: test.sendersCountRetransmits))
            hasHeader = true
        } else if test.settings.streamCount > 1 {
            output.report(Self.separator)
        }
        for sum in sums {
            for stream in sum.streams { output.report(line(test, "[\(Numbers.padded(Int(stream.descriptor), width: 3))]", stream.interval, isSender: sum.isSender)) }
            guard test.settings.streamCount > 1 else { continue }
            var total = sum.interval
            (total.byteCount, total.retransmitCount, total.packetCount, total.errorCount, total.jitter) = (sum.byteCount, sum.retransmitCount, sum.packetCount, sum.lost, sum.jitter)
            output.report(line(test, "[SUM]", total, isSender: sum.isSender, isSum: true))
        }
    }

    private func header(_ test: Test, isDatagramSender: Bool, hasWindow: Bool, countsRetransmits: Bool) -> String {
        let start = "[ ID]\(test.isBidirectional ? "[Role]" : "") Interval           Transfer     Bitrate"
        if test.settings.isDatagrams { return start + (isDatagramSender ? "         Total Datagrams" : "         Jitter    Lost/Total Datagrams") }
        return start + (countsRetransmits ? "         Retr" + (hasWindow ? "  Cwnd" : "") : "")
    }

    private func role(_ test: Test, isSender: Bool) -> String { test.isBidirectional ? "[\(isSender ? "TX" : "RX")-\(test.isClient ? "C" : "S")]" : "" }

    /// What every line begins with: whose it is, when, how much, and how fast.
    private func start(_ test: Test, _ name: String, _ first: Double, _ last: Double, _ byteCount: Int, _ rate: Double, isSender: Bool) -> String {
        let times = "\(Numbers.fixed(first, 2, width: 6))-\(Numbers.fixed(last, 2, width: -6))"
        return "\(name)\(role(test, isSender: isSender)) \(times) sec  \(Numbers.amount(Double(byteCount), "A"))s  \(Numbers.amount(rate, options.unit))s/sec"
    }

    private func line(_ test: Test, _ name: String, _ interval: IntervalMeasurement, isSender: Bool, isSum: Bool = false) -> String {
        let begin = test.streams[0].start, omitted = interval.isOmitted ? Self.omitted : ""
        // (What was omitted counts its own time.)
        let origin = interval.isOmitted ? test.streams[0].fixedStart : begin
        func seconds(_ time: UInt64) -> Double { time > origin ? Double(time - origin) * 1e-9 : 0 }
        let start = start(test, name, seconds(interval.start), seconds(interval.end), interval.byteCount, Summary.rate(interval.byteCount, interval.seconds), isSender: isSender)
        if test.settings.isDatagrams {
            if isSender { return "\(start) \(test.isBidirectional ? "          " : "") \(interval.packetCount)  \(omitted)" }
            return "\(start)  \(datagrams(interval.jitter, interval.errorCount, interval.packetCount, interval.lostPercent))  \(omitted)"
        }
        guard isSender, test.sendersCountRetransmits else { return "\(start)                  \(omitted)" }
        let count = "\(start)  \(Numbers.padded(interval.retransmitCount, width: 3))"
        return isSum ? "\(count)             \(omitted)" : "\(count)   \(Numbers.amount(Double(interval.congestionWindow), "A"))s       \(omitted)"
    }

    private func datagrams(_ jitter: Double, _ lost: Int?, _ count: Int, _ percent: Double) -> String {
        let time = "\(Numbers.fixed(jitter * 1000, 3, width: 5)) ms  "
        guard let lost else { return "\(time)Unknown/\(count)" }
        return "\(time)\(lost)/\(count) (\(Numbers.general(percent, 2))%)"
    }

    // MARK: The end

    func reportSummary(_ test: Test) {
        output.report(Self.separator)
        if options.isVerbose { output.report("Test Complete. Summary Results:") }
        output.report(header(test, isDatagramSender: false, hasWindow: false, countsRetransmits: test.sendersCountRetransmits || test.remoteCountsRetransmits))
        for (index, isSender) in test.directions.enumerated() {
            let summary = Summary(test, isSender: isSender)
            for stream in summary.streams { report(test, summary, stream) }
            if test.settings.streamCount > 1 { reportSum(test, summary) }
            if options.isVerbose { reportProcessor(test, isSender: isSender) }
            guard index == 0, test.isClient else { continue }
            switch test.serverOutput {
            case let .text(text): output.report("\nServer output:\n\(text)")
            case let .json(value):
                output.report("\nServer JSON output:\n\(String(decoding: value.text(.indented), as: UTF8.self))")
            case nil: break
            }
        }
    }

    /// Whether this end can tell what a sender, or a receiver, has: a server reports before it hears from its client.
    private func knows(_ test: Test, sender: Bool, _ summary: Summary) -> Bool { test.isClient || summary.isSender == sender }

    private func report(_ test: Test, _ summary: Summary, _ stream: Summary.Stream) {
        let name = "[\(Numbers.padded(Int(stream.stream.descriptor), width: 3))]", isDatagrams = test.settings.isDatagrams
        func start(_ byteCount: Int, _ seconds: Double) -> String {
            self.start(test, name, 0, seconds, byteCount, Summary.rate(byteCount, seconds), isSender: summary.isSender)
        }
        if knows(test, sender: true, summary) {
            let start = start(stream.sent, summary.senderSeconds)
            if isDatagrams {
                output.report("\(start)  \(datagrams(0, 0, stream.senderPacketCount, 0))  sender")
            } else if summary.countsRetransmits {
                output.report("\(start)  \(Numbers.padded(stream.stream.retransmitCount, width: 3))            sender")
            } else {
                output.report("\(start)                  sender")
            }
        } else if options.isVerbose {
            output.report("\(name) (sender statistics not available)")
        }
        if isDatagrams, stream.outOfOrder > 0 {
            let times = "\(Numbers.fixed(0, 1, width: 4))-\(Numbers.fixed(summary.senderSeconds, 1, width: 4))"
            output.report("[SUM]\(role(test, isSender: summary.isSender)) \(times) sec  \(stream.outOfOrder) datagrams received out-of-order")
        }
        if let path = test.options.file, let size = stream.stream.fileByteCount {
            let count = summary.isSender ? stream.sent : stream.received, percent = size > 0 ? Int(Double(count) / Double(size) * 100) : 100
            output.report("        Sent \(Numbers.amount(Double(count), "A")) / \(Numbers.amount(Double(size), "A")) (\(percent)%) of \(path)")
        }
        if knows(test, sender: false, summary) {
            let start = start(stream.received, summary.receiverSeconds)
            output.report(isDatagrams ? "\(start)  \(datagrams(stream.stream.jitter, stream.lost, stream.receiverPacketCount, stream.lostOfReceived))  receiver" : "\(start)                  receiver")
        } else if options.isVerbose {
            output.report("\(name) (receiver statistics not available)")
        }
    }

    private func reportSum(_ test: Test, _ summary: Summary) {
        let isDatagrams = test.settings.isDatagrams
        func start(_ byteCount: Int, _ seconds: Double) -> String {
            self.start(test, "[SUM]", 0, seconds, byteCount, Summary.rate(byteCount, seconds), isSender: summary.isSender)
        }
        if knows(test, sender: true, summary) {
            let start = start(summary.sent, summary.senderSeconds)
            if isDatagrams {
                output.report("\(start)  \(datagrams(0, 0, summary.senderPacketCount, 0))  sender")
            } else if summary.countsRetransmits {
                output.report("\(start)  \(Numbers.padded(summary.retransmitCount, width: 3))             sender")
            } else {
                output.report("\(start)                  sender")
            }
        } else if options.isVerbose, !isDatagrams {
            output.report("[SUM] (sender statistics not available)")
        }
        if knows(test, sender: false, summary) {
            let start = start(summary.received, summary.receiverSeconds)
            output.report(isDatagrams ? "\(start)  \(datagrams(summary.jitter, summary.lost, summary.receiverPacketCount, summary.lostPercent))  receiver" : "\(start)                  receiver")
        } else if options.isVerbose, !isDatagrams {
            output.report("[SUM] (receiver statistics not available)")
        }
    }

    private func reportProcessor(_ test: Test, isSender: Bool) {
        // With both directions the numbers are the same for each: iperf3 tells them once, under both names.
        guard isSender else { return }
        func use(_ use: ProcessorUse) -> String { "\(Numbers.fixed(use.total, 1))% (\(Numbers.fixed(use.user, 1))%u/\(Numbers.fixed(use.system, 1))%s)" }
        for isSender in test.isBidirectional ? [true, false] : [true] {
            let (local, remote) = isSender ? ("sender", "receiver") : ("receiver", "sender")
            output.report("CPU Utilization: local/\(local) \(use(test.processorUse)), remote/\(remote) \(use(test.remoteProcessorUse))")
        }
        guard !test.settings.isDatagrams else { return }
        if let name = isSender ? test.congestionUsed : test.remoteCongestionUsed { output.report("snd_tcp_congestion \(name)") }
        if let name = isSender ? test.remoteCongestionUsed : test.congestionUsed { output.report("rcv_tcp_congestion \(name)") }
    }
}
