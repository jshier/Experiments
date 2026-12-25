package import BytesJSON
internal import SwerfCore

/// Reports as JSON, with iperf3's names and in its order.
struct JSONReport {
    private var start = JSONObject(), connected: [JSONValue] = [], intervals: [JSONValue] = [], end = JSONObject()
    private var error: String?
    private let options: ReportOptions

    init(_ options: ReportOptions) {
        self.options = options
        start = ["connected": [], "version": .string(SwerfTool.version), "system_info": .string(SwerfTool.system)]
    }

    private static func integer(_ value: Int) -> JSONValue { .integer(Int64(value)) }
    private static func flag(_ value: Bool) -> JSONValue { value ? 1 : 0 }

    /// Everything so far, as one object.
    func value(_ test: Test?) -> JSONValue {
        var top: JSONObject = ["start": .object(startObject), "intervals": .array(intervals), "end": .object(end)]
        if let error { top.append("error", .string(error)) }
        if let title = test?.settings.title { top.append("title", .string(title)) }
        if let data = test?.settings.extraData { top.append("extra_data", .string(data)) }
        switch test?.serverOutput {
        case let .json(value): top.append("server_output_json", value)
        case let .text(text): top.append("server_output_text", .string(text))
        case nil: break
        }
        return .object(top)
    }

    /// (The streams come first, and are known last.)
    private var startObject: JSONObject {
        var object = start
        object.members[0].value = .array(connected)
        return object
    }

    mutating func setError(_ text: String) { if error == nil { error = text } }

    // MARK: The start

    mutating func agreed(_ test: Test, milliseconds: Int) {
        let settings = test.settings
        start.append("timestamp", [
            "time": .string(Reporter.timeText(milliseconds / 1000)), "timesecs": Self.integer(milliseconds / 1000), "timemillisecs": Self.integer(milliseconds),
        ])
        start.append(test.isClient ? "connecting_to" : "accepted_connection", [
            "host": .string(test.isClient ? test.peerName : test.plainPeerAddress), "port": Self.integer(test.isClient ? test.port : test.peerPort),
        ])
        start.append("cookie", .string(test.cookieText))
        if !settings.isDatagrams {
            if settings.segmentByteCount > 0 { start.append("tcp_mss", Self.integer(settings.segmentByteCount)) } else { start.append("tcp_mss_default", Self.integer(test.segmentByteCount)) }
        }
        start.append("target_bitrate", .integer(Int64(clamping: settings.rate)))
        start.append("fq_rate", .integer(Int64(clamping: settings.pacingRate)))
    }

    mutating func connected(_ stream: TestStream) {
        connected.append([
            "socket": .integer(Int64(stream.descriptor)), "local_host": .string(stream.localAddress), "local_port": Self.integer(stream.localPort),
            "remote_host": .string(stream.remoteAddress), "remote_port": Self.integer(stream.remotePort),
        ])
    }

    /// - Returns: The whole start, for a stream of events.
    mutating func started(_ test: Test) -> JSONValue {
        let settings = test.settings, offload = Self.flag(settings.usesSegmentationOffload)
        start.append("sock_bufsize", Self.integer(settings.windowByteCount))
        start.append("sndbuf_actual", Self.integer(test.sendBufferByteCount))
        start.append("rcvbuf_actual", Self.integer(test.receiveBufferByteCount))
        start.append("test_start", [
            "protocol": settings.isDatagrams ? "UDP" : "TCP", "num_streams": Self.integer(settings.streamCount), "blksize": Self.integer(settings.blockByteCount),
            "omit": Self.integer(settings.omission), "duration": Self.integer(settings.duration), "bytes": Self.integer(settings.byteCount), "blocks": Self.integer(settings.blockCount),
            "reverse": Self.flag(settings.direction == .reverse), "tos": Self.integer(settings.trafficClass), "target_bitrate": .integer(Int64(clamping: settings.rate)),
            "bidir": Self.flag(settings.direction == .bidirectional), "fqrate": .integer(Int64(clamping: settings.pacingRate)), "interval": .double(test.options.interval),
            "gso": offload, "gro": offload,
        ])
        return .object(startObject)
    }

    // MARK: Intervals

    /// What each measurement begins with.
    private static func measured(_ from: Double, _ to: Double, _ seconds: Double, _ byteCount: Int) -> JSONObject {
        [
            "start": .double(from), "end": .double(to), "seconds": .double(seconds), "bytes": integer(byteCount), "bits_per_second": .double(Summary.rate(byteCount, seconds) * 8),
        ]
    }

    private static func appendLoss(_ jitter: Double, _ lost: Int, _ count: Int, _ percent: Double, to object: inout JSONObject) {
        object.append("jitter_ms", .double(jitter * 1000))
        object.append("lost_packets", integer(lost))
        object.append("packets", integer(count))
        object.append("lost_percent", .double(percent))
    }

    /// - Returns: The interval, or `nil` if there's nothing to tell.
    mutating func interval(_ test: Test) -> JSONValue? {
        guard let sums = test.intervalSums else { return nil }
        let isDatagrams = test.settings.isDatagrams
        func measured(_ interval: IntervalMeasurement, _ byteCount: Int) -> JSONObject {
            let origin = interval.isOmitted ? test.streams[0].fixedStart : test.streams[0].start
            func seconds(_ time: UInt64) -> Double { time > origin ? Double(time - origin) * 1e-9 : 0 }
            return Self.measured(seconds(interval.start), seconds(interval.end), interval.seconds, byteCount)
        }
        var streams: [JSONValue] = [], totals: [(String, JSONValue)] = []
        for sum in sums {
            for stream in sum.streams {
                let interval = stream.interval
                var object: JSONObject = ["socket": .integer(Int64(stream.descriptor))]
                object.members += measured(interval, interval.byteCount).members
                if !isDatagrams, sum.isSender, test.sendersCountRetransmits {
                    object.append("retransmits", Self.integer(interval.retransmitCount))
                    object.append("snd_cwnd", Self.integer(interval.congestionWindow))
                    object.append("snd_wnd", Self.integer(interval.sendWindow))
                    object.append("rtt", Self.integer(interval.roundTripTime))
                    object.append("rttvar", Self.integer(interval.roundTripVariance))
                    // (Not to be had from the system: -1, as iperf3 has them.)
                    object.append("pmtu", -1)
                    object.append("reorder", -1)
                } else if isDatagrams, sum.isSender {
                    object.append("packets", Self.integer(interval.packetCount))
                } else if isDatagrams {
                    Self.appendLoss(interval.jitter, interval.errorCount, interval.packetCount, interval.lostPercent, to: &object)
                }
                object.append("omitted", .bool(interval.isOmitted))
                object.append("sender", .bool(sum.isSender))
                streams.append(.object(object))
            }
            var object = measured(sum.interval, sum.byteCount)
            if !isDatagrams, sum.isSender, test.sendersCountRetransmits {
                object.append("retransmits", Self.integer(sum.retransmitCount))
            } else if isDatagrams, sum.isSender {
                object.append("packets", Self.integer(sum.packetCount))
            } else if isDatagrams {
                Self.appendLoss(sum.jitter, sum.lost, sum.packetCount, IntervalMeasurement.lostPercent(sum.lost, of: sum.packetCount), to: &object)
            }
            object.append("omitted", .bool(sum.interval.isOmitted))
            object.append("sender", .bool(sum.isSender))
            totals.append((Self.sumName("sum", test, isSender: sum.isSender), .object(object)))
        }
        var object: JSONObject = ["streams": .array(streams)]
        for (name, total) in totals { object.append(name, total) }
        let value = JSONValue.object(object)
        // A long test's intervals are kept only for who gets them all together.
        if options.json != .stream || !test.isClient && test.settings.getsServerOutput { intervals.append(value) }
        return value
    }

    /// The names say which way it goes: what the server sends of both directions is the reverse, at either end.
    private static func sumName(_ name: String, _ test: Test, isSender: Bool) -> String { test.isBidirectional && test.isClient != isSender ? "\(name)_bidir_reverse" : name }

    // MARK: The end

    mutating func summarize(_ test: Test) {
        var streams: [JSONValue] = [], totals = JSONObject()
        let isDatagrams = test.settings.isDatagrams, directions = test.directions
        for isSender in directions {
            let summary = Summary(test, isSender: isSender), sender = JSONValue.bool(isSender)
            for stream in summary.streams {
                let socket: JSONObject = ["socket": .integer(Int64(stream.stream.descriptor))]
                var sent = socket, object = JSONObject()
                sent.members += Self.measured(0, summary.senderSeconds, summary.senderSeconds, stream.sent).members
                if isDatagrams {
                    Self.appendLoss(stream.stream.jitter, stream.lost ?? 0, stream.packetCount, stream.lostOfSent, to: &sent)
                    sent.append("out_of_order", Self.integer(stream.outOfOrder))
                    sent.append("sender", sender)
                    object.append("udp", .object(sent))
                } else {
                    if summary.countsRetransmits {
                        sent.append("retransmits", Self.integer(stream.stream.retransmitCount))
                        sent.append("reorder", isSender ? -1 : 0)
                        sent.append("max_snd_cwnd", Self.integer(stream.stream.maximumCongestionWindow))
                        sent.append("max_snd_wnd", Self.integer(stream.stream.maximumSendWindow))
                        sent.append("max_rtt", Self.integer(stream.stream.maximumRoundTripTime))
                        sent.append("min_rtt", Self.integer(stream.stream.minimumRoundTripTime))
                        sent.append("mean_rtt", Self.integer(stream.stream.meanRoundTripTime))
                    }
                    sent.append("sender", sender)
                    object.append("sender", .object(sent))
                }
                if let path = test.options.file, let size = stream.stream.fileByteCount {
                    func percent(_ count: Int) -> JSONValue { Self.integer(size > 0 ? Int(Double(count) / Double(size) * 100) : 100) }
                    object.append("diskfile", [
                        "sent": Self.integer(stream.sent), "received": Self.integer(stream.received), "size": Self.integer(size), "percent_sent": percent(stream.sent),
                        "percent_received": percent(stream.received), "filename": .string(path),
                    ])
                }
                if !isDatagrams {
                    var received = socket
                    // (`seconds` is this end's time, not the receiver's: iperf3's way.)
                    received.members += [
                        .init(name: "start", value: 0), .init(name: "end", value: .double(summary.receiverSeconds)), .init(name: "seconds", value: .double(summary.seconds)),
                        .init(name: "bytes", value: Self.integer(stream.received)), .init(name: "bits_per_second", value: .double(Summary.rate(stream.received, summary.receiverSeconds) * 8)),
                        .init(name: "sender", value: sender),
                    ]
                    object.append("receiver", .object(received))
                }
                streams.append(.object(object))
            }
            appendTotals(test, summary, to: &totals)
        }
        end = ["streams": .array(streams)]
        end.members += totals.members
        end.append("cpu_utilization_percent", [
            "host_total": .double(test.processorUse.total), "host_user": .double(test.processorUse.user), "host_system": .double(test.processorUse.system),
            "remote_total": .double(test.remoteProcessorUse.total), "remote_user": .double(test.remoteProcessorUse.user), "remote_system": .double(test.remoteProcessorUse.system),
        ])
        guard !isDatagrams, let sends = directions.last else { return }
        if let name = sends ? test.congestionUsed : test.remoteCongestionUsed { end.append("sender_tcp_congestion", .string(name)) }
        if let name = sends ? test.remoteCongestionUsed : test.congestionUsed { end.append("receiver_tcp_congestion", .string(name)) }
    }

    private func appendTotals(_ test: Test, _ summary: Summary, to totals: inout JSONObject) {
        func name(_ name: String) -> String { Self.sumName(name, test, isSender: summary.isSender) }
        var sent = Self.measured(0, summary.senderSeconds, summary.senderSeconds, summary.sent)
        var received = Self.measured(0, summary.receiverSeconds, summary.receiverSeconds, summary.received)
        if test.settings.isDatagrams {
            // The oldest of the three: what was sent, in the receiver's time.
            var sum: JSONObject = [
                "start": 0, "end": .double(summary.receiverSeconds), "seconds": .double(summary.receiverSeconds), "bytes": Self.integer(summary.sent),
                "bits_per_second": .double(Summary.rate(summary.sent, summary.senderSeconds) * 8),
            ]
            Self.appendLoss(summary.jitter, summary.lost, summary.packetCount, summary.lostPercent, to: &sum)
            sum.append("sender", .bool(summary.isSender))
            totals.append(name("sum"), .object(sum))
            Self.appendLoss(0, 0, summary.senderPacketCount, 0, to: &sent)
            sent.append("sender", true)
            Self.appendLoss(summary.jitter, summary.lost, summary.receiverPacketCount, summary.lostPercent, to: &received)
            received.append("sender", false)
        } else {
            if summary.countsRetransmits { sent.append("retransmits", Self.integer(summary.retransmitCount)) }
            sent.append("sender", .bool(summary.isSender))
            received.append("sender", .bool(summary.isSender))
        }
        totals.append(name("sum_sent"), .object(sent))
        totals.append(name("sum_received"), .object(received))
    }

    /// `end`, for a stream of events; and what goes before it there.
    var endValue: JSONValue { .object(end) }
    var errorValue: JSONValue? { error.map(JSONValue.string) }
}
