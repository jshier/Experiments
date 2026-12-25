internal import BytesSockets
internal import Darwin

/// A connection's state, as the system tells it (`TCP_CONNECTION_INFO`).
package struct ConnectionMeasurement: Equatable, Sendable {
    package var retransmitCount = 0
    /// Bytes.
    package var congestionWindow = 0, sendWindow = 0
    /// Microseconds, as iperf3 has them (the system's milliseconds under another name: they're what iperf3 prints here).
    package var roundTripTime = 0, roundTripVariance = 0

    init?(_ descriptor: Int32) {
        var info = tcp_connection_info(), count = socklen_t(MemoryLayout<tcp_connection_info>.size)
        // Unsafe: `getsockopt` fills the structure. Safe: it's told its size.
        guard unsafe getsockopt(descriptor, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &count) == 0 else { return nil }
        retransmitCount = Int(info.tcpi_txretransmitpackets)
        congestionWindow = Int(info.tcpi_snd_cwnd)
        sendWindow = Int(info.tcpi_snd_wnd)
        roundTripTime = Int(info.tcpi_srtt)
        roundTripVariance = Int(info.tcpi_rttvar)
    }
}

/// What a stream did between two reports.
package struct IntervalMeasurement: Equatable, Sendable {
    package var start: UInt64 = 0, end: UInt64 = 0
    package var byteCount = 0
    package var isOmitted = false
    package var retransmitCount = 0
    package var congestionWindow = 0, sendWindow = 0, roundTripTime = 0, roundTripVariance = 0
    package var packetCount = 0, outOfOrderCount = 0, errorCount = 0
    package var jitter = 0.0

    package var seconds: Double { Double(end &- start) * 1e-9 }
}

/// One of a test's streams, as the main thread knows it.
package final class TestStream {
    /// 1, 3, 4, 5, …: iperf3's, which both ends must agree on.
    package let id: Int
    package let isSender: Bool
    /// The socket's, which stands for the stream in reports.
    package let descriptor: Int32
    package let localAddress: String, localPort: Int, remoteAddress: String, remotePort: Int
    package let file: Int32
    let counters = StreamCounters()

    /// How large the file is that's sent, or received.
    package var fileByteCount: Int? {
        guard file >= 0 else { return nil }
        var status = stat()
        // Unsafe: `fstat` fills the structure. Safe: it's the type it takes.
        return unsafe fstat(file, &status) == 0 ? Int(status.st_size) : nil
    }

    /// When the test began, and when what counts of it did.
    package private(set) var fixedStart: UInt64 = 0, start: UInt64 = 0
    /// The last measurement's end.
    package private(set) var end: UInt64 = 0
    package private(set) var interval = IntervalMeasurement()
    private var hasInterval = false

    // What had been counted when the omitted part ended, and at the last measurement.
    package private(set) var omittedByteCount = 0
    private var measuredByteCount = 0
    private var measured = DatagramStatistics()
    private var measuredRetransmitCount = 0
    private var frozen: (byteCount: Int, statistics: DatagramStatistics)?

    // The connection, over the whole test.
    package private(set) var maximumCongestionWindow = 0, maximumSendWindow = 0, maximumRoundTripTime = 0, minimumRoundTripTime = 0
    private var roundTripTimeSum = 0, roundTripTimeCount = 0
    package var meanRoundTripTime: Int { roundTripTimeCount == 0 ? 0 : roundTripTimeSum / roundTripTimeCount }

    // The results: this end's, and from the exchange the other's.
    package var sentByteCount = 0, receivedByteCount = 0
    package var retransmitCount = 0
    package var senderSeconds = 0.0, receiverSeconds = 0.0
    package var jitter = 0.0
    package var errorCount = 0, omittedErrorCount = 0
    package var packetCount = 0, omittedPacketCount = 0
    package var peerPacketCount = 0, peerOmittedPacketCount = 0
    package var outOfOrderCount = 0, omittedOutOfOrderCount = 0

    init(_ descriptor: Int32, id: Int, isSender: Bool, file: Int32) {
        self.descriptor = descriptor
        self.id = id
        self.isSender = isSender
        self.file = file
        let local = SocketAddress.described(descriptor, peer: false), remote = SocketAddress.described(descriptor, peer: true)
        (localAddress, localPort) = (Self.plain(local.address), local.port)
        (remoteAddress, remotePort) = (Self.plain(remote.address), remote.port)
    }

    /// An IPv4 address that a listener for both families gives as an IPv6 one, as what it is.
    package static func plain(_ address: String) -> String { address.hasPrefix("::ffff:") ? String(address.dropFirst(7)) : address }

    /// Seconds of the test that count.
    package var seconds: Double { Double(end &- start) * 1e-9 }

    func begin(at time: UInt64) {
        fixedStart = time
        start = time
        end = time
    }

    /// The counters as they are; as they were, once the test is over.
    private func current(_ restartCount: UInt32) -> (byteCount: Int, statistics: DatagramStatistics) { frozen ?? (counters.byteCount, counters.statistics(restartCount: restartCount)) }

    /// What's counted from now on isn't part of the test any more.
    func freeze(_ restartCount: UInt32) { frozen = current(restartCount) }

    /// The omitted part is over.
    func restart(at time: UInt64, _ restartCount: UInt32, countsRetransmits: Bool) {
        let (byteCount, statistics) = current(restartCount)
        omittedByteCount = byteCount
        measuredByteCount = byteCount
        omittedPacketCount = statistics.packetCount
        omittedErrorCount = statistics.errorCount
        omittedOutOfOrderCount = statistics.outOfOrderCount
        // (iperf3 counts the omitted datagrams in the first interval too, unless one ended with them.)
        measured = statistics
        if countsRetransmits, let connection = ConnectionMeasurement(descriptor) { measuredRetransmitCount = connection.retransmitCount }
        retransmitCount = 0
        start = time
        end = time
    }

    /// The test was over before the last measurement.
    func endEarlier(at time: UInt64) { end = time }

    /// Measures what happened since the last time.
    ///
    /// - Returns: The bytes that were moved.
    func measure(at time: UInt64, _ restartCount: UInt32, isOmitted: Bool, isDatagrams: Bool, countsRetransmits: Bool) -> Int {
        let (byteCount, statistics) = current(restartCount)
        var result = IntervalMeasurement(start: hasInterval ? end : start, end: time, byteCount: byteCount - measuredByteCount, isOmitted: isOmitted)
        measuredByteCount = byteCount
        end = time
        hasInterval = true
        if isDatagrams {
            result.packetCount = statistics.packetCount - measured.packetCount
            result.outOfOrderCount = statistics.outOfOrderCount - measured.outOfOrderCount
            result.errorCount = statistics.errorCount - measured.errorCount
            result.jitter = statistics.jitter
            measured = statistics
            packetCount = statistics.packetCount
            errorCount = statistics.errorCount
            outOfOrderCount = statistics.outOfOrderCount
            jitter = statistics.jitter
        } else if countsRetransmits, let connection = ConnectionMeasurement(descriptor) {
            result.retransmitCount = connection.retransmitCount - measuredRetransmitCount
            retransmitCount += result.retransmitCount
            measuredRetransmitCount = connection.retransmitCount
            result.congestionWindow = connection.congestionWindow
            result.sendWindow = connection.sendWindow
            result.roundTripTime = connection.roundTripTime
            result.roundTripVariance = connection.roundTripVariance
            maximumCongestionWindow = max(maximumCongestionWindow, connection.congestionWindow)
            maximumSendWindow = max(maximumSendWindow, connection.sendWindow)
            maximumRoundTripTime = max(maximumRoundTripTime, connection.roundTripTime)
            if minimumRoundTripTime == 0 || connection.roundTripTime < minimumRoundTripTime { minimumRoundTripTime = connection.roundTripTime }
            roundTripTimeSum += connection.roundTripTime
            roundTripTimeCount += 1
        }
        if isSender { sentByteCount = byteCount - omittedByteCount } else { receivedByteCount = byteCount - omittedByteCount }
        interval = result
        return result.byteCount
    }
}
