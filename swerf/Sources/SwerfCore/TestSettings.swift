package import BytesJSON

/// What a test is: what the client asks for, and tells the server.
package struct TestSettings: Equatable, Sendable {
    package enum Direction: Equatable, Sendable {
        /// The client sends.
        case forward
        /// The server does.
        case reverse
        case bidirectional
    }

    package enum Limits {
        package static let omission = 600, duration = 86400, streamCount = 128, blockByteCount = 1 << 20, bufferByteCount = 512 << 20, segmentByteCount = 32767
        package static let burst = 1000, datagramByteCounts = 16...65507
    }

    package static let defaultBlockByteCount = 128 << 10
    package static let defaultDatagramByteCount = 1460

    package var isDatagrams = false
    /// Seconds at the start that don't count.
    package var omission = 0
    /// Seconds; 0 for none.
    package var duration = 10
    /// `-n`; 0 for none.
    package var byteCount = 0
    /// `-k`; 0 for none.
    package var blockCount = 0
    package var segmentByteCount = 0
    package var hasNoDelay = false
    package var streamCount = 1
    package var direction = Direction.forward
    /// The sockets' buffers; 0 for the system's.
    package var windowByteCount = 0
    /// Whether the window is what a datagram needs, and not what somebody asked for.
    var hasOwnWindow = false
    /// 0, for datagrams, for what fits the path.
    package var blockByteCount = defaultBlockByteCount
    /// Bits a second for each stream; 0 for no limit.
    package var rate: UInt64 = 0
    package var pacingRate: UInt64 = 0
    package var pacingTimer = 1000
    package var burst = 0
    package var usesSegmentationOffload = false
    package var trafficClass = 0
    package var title: String?
    package var extraData: String?
    package var congestion: String?
    package var getsServerOutput = false
    package var uses64BitCounters = false
    package var repeatsPayload = false
    package var isZeroCopy = false
    package var doesNotFragment = false
    package var skipsReceiveCopy = false
    package var authorizationToken: String?

    package init() {}

    /// How many streams there are, in both directions together.
    package var totalStreamCount: Int { direction == .bidirectional ? 2 * streamCount : streamCount }

    /// Bits a second for all streams together, whatever a client asked for.
    package var totalRate: UInt64 { Self.total(rate, totalStreamCount) }

    private static func total(_ rate: UInt64, _ count: Int) -> UInt64 {
        let (result, overflows) = rate.multipliedReportingOverflow(by: UInt64(count))
        return overflows ? .max : result
    }
}

// MARK: - As messages

package extension TestSettings {
    /// iperf3's version, which this speaks as.
    static let protocolVersion = "3.22.2"

    /// The parameters, in iperf3's order.
    var message: JSONValue {
        var object = JSONObject()
        func flag(_ name: String, _ isSet: Bool) { if isSet { object.append(name, true) } }
        func number(_ name: String, _ value: Int) { if value != 0 { object.append(name, .integer(Int64(value))) } }
        func text(_ name: String, _ value: String?) { if let value { object.append(name, .string(value)) } }

        object.append(isDatagrams ? "udp" : "tcp", true)
        object.append("omit", .integer(Int64(omission)))
        object.append("time", .integer(Int64(duration)))
        object.append("num", .integer(Int64(byteCount)))
        object.append("blockcount", .integer(Int64(blockCount)))
        number("MSS", segmentByteCount)
        flag("nodelay", hasNoDelay)
        object.append("parallel", .integer(Int64(streamCount)))
        flag("reverse", direction == .reverse)
        flag("bidirectional", direction == .bidirectional)
        number("window", windowByteCount)
        number("len", blockByteCount)
        number("bandwidth", Int(clamping: rate))
        number("fqrate", Int(clamping: pacingRate))
        number("pacing_timer", pacingTimer)
        number("burst", burst)
        if isDatagrams {
            // (Linux's offloads: what the other end may do with them is up to it.)
            let offloads: Int64 = usesSegmentationOffload ? 1 : 0
            object.append("gso", .integer(offloads))
            object.append("gso_dg_size", .integer(usesSegmentationOffload ? Int64(blockByteCount) : 0))
            object.append("gso_bf_size", .integer(usesSegmentationOffload && blockByteCount > 0 ? Int64(min(65507 / blockByteCount, 64) * blockByteCount) : 65507))
            object.append("gro", .integer(offloads))
            object.append("gro_bf_size", 65507)
        }
        number("TOS", trafficClass)
        text("title", title)
        text("extra_data", extraData)
        text("congestion", congestion)
        number("get_server_output", getsServerOutput ? 1 : 0)
        number("udp_counters_64bit", uses64BitCounters ? 1 : 0)
        number("repeating_payload", repeatsPayload ? 1 : 0)
        number("zerocopy", isZeroCopy ? 1 : 0)
        number("dont_fragment", doesNotFragment ? 1 : 0)
        text("authtoken", authorizationToken)
        number("skip_rx_copy", skipsReceiveCopy ? 1 : 0)
        object.append("client_version", .string(Self.protocolVersion))
        return .object(object)
    }

    /// Reads a client's parameters, with iperf3's checks: of several things that are wrong, the last is told.
    ///
    /// - Parameter hasFile: Whether the server has a file (`-F`), which datagrams can't go to.
    init(message: JSONValue, hasFile: Bool = false) throws(TestFailure) {
        self.init()
        guard case .object = message else { throw TestFailure(.receivingParameters) }
        var failure: TestFailure.Code?
        func isSet(_ name: String) -> Bool { message[name]?.bool == true }
        func number(_ name: String, in range: ClosedRange<Int64>, _ code: TestFailure.Code) -> Int? {
            guard let value = message[name]?.wholeNumber else { return nil }
            guard range.contains(value) else {
                failure = code
                return nil
            }
            return Int(value)
        }
        let any: ClosedRange<Int64> = 0...Int64.max, whole: ClosedRange<Int64> = 0...Int64(Int32.max)

        if isSet("udp") {
            if hasFile { failure = .datagramsAndFile } else { isDatagrams = true }
        }
        if isSet("sctp") { failure = .noSCTP }
        omission = number("omit", in: 0...Int64(Limits.omission), .omission) ?? 0
        // (No `affinity` here: a client that asks for a core is told so.)
        if message["server_affinity"]?.wholeNumber != nil { failure = .affinity }
        duration = number("time", in: 0...Int64(Limits.duration), .duration) ?? duration
        byteCount = number("num", in: any, .receivingParameters) ?? 0
        blockCount = number("blockcount", in: any, .receivingParameters) ?? 0
        segmentByteCount = number("MSS", in: 0...Int64(Limits.segmentByteCount), .segmentSize) ?? 0
        hasNoDelay = isSet("nodelay")
        streamCount = number("parallel", in: 1...Int64(Limits.streamCount), .streamCount) ?? 1
        if isSet("reverse") { direction = .reverse }
        if isSet("bidirectional") { direction = .bidirectional }
        windowByteCount = number("window", in: 0...Int64(Limits.bufferByteCount), .bufferSize) ?? 0
        blockByteCount = number("len", in: 0...Int64(Limits.blockByteCount), .blockSize) ?? blockByteCount
        usesSegmentationOffload = number("gso", in: whole, .receivingParameters) ?? 0 != 0
        _ = number("gso_dg_size", in: whole, .receivingParameters)
        _ = number("gso_bf_size", in: 0...65507, .receivingParameters)
        _ = number("gro", in: 0...1, .receivingParameters)
        _ = number("gro_bf_size", in: 0...65507, .receivingParameters)
        rate = UInt64(number("bandwidth", in: any, .receivingParameters) ?? 0)
        pacingRate = UInt64(number("fqrate", in: any, .receivingParameters) ?? 0)
        pacingTimer = number("pacing_timer", in: whole, .receivingParameters) ?? pacingTimer
        burst = number("burst", in: 1...Int64(Limits.burst), .burst) ?? 0
        trafficClass = number("TOS", in: 0...255, .trafficClass) ?? 0
        title = message["title"]?.string
        extraData = message["extra_data"]?.string
        congestion = message["congestion"]?.string
        getsServerOutput = message["get_server_output"]?.wholeNumber != nil
        uses64BitCounters = message["udp_counters_64bit"]?.wholeNumber != nil
        repeatsPayload = message["repeating_payload"]?.wholeNumber != nil
        isZeroCopy = message["zerocopy"]?.wholeNumber ?? 0 != 0
        doesNotFragment = message["dont_fragment"]?.wholeNumber ?? 0 != 0
        skipsReceiveCopy = message["skip_rx_copy"]?.wholeNumber ?? 0 != 0
        authorizationToken = message["authtoken"]?.string

        if !isDatagrams, blockByteCount == 0 { throw TestFailure(.blockSize) }
        if isDatagrams, !Limits.datagramByteCounts.contains(blockByteCount) { throw TestFailure(.datagramSize) }
        if let failure { throw TestFailure(failure) }
    }

    /// What a server doesn't allow.
    ///
    /// - Parameters:
    ///   - maximumDuration: Seconds; 0 for no limit.
    ///   - maximumRate: Bits a second for all streams together; 0 for no limit.
    func check(maximumDuration: Int, maximumRate: UInt64) throws(TestFailure) {
        var failure: TestFailure.Code?
        if maximumDuration > 0, duration + omission > maximumDuration || duration == 0 { failure = .durationExceedsServers }
        if maximumRate > 0, totalRate > maximumRate || Self.total(pacingRate, totalStreamCount) > maximumRate { failure = .totalRate }
        if let failure { throw TestFailure(failure) }
    }
}

package extension JSONValue {
    /// A number as cJSON gives it for an integer: cut to a whole one, within 64 bits.
    var wholeNumber: Int64? {
        switch self {
        case let .integer(value): value
        case let .double(value): value.isNaN ? 0 : value >= 0x1p63 ? .max : value <= -0x1p63 ? .min : Int64(value)
        default: nil
        }
    }

    /// A number of either kind.
    var number: Double? {
        switch self {
        case let .integer(value): Double(value)
        case let .double(value): value
        default: nil
        }
    }
}
