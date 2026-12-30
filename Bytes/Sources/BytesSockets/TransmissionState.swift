#if canImport(Darwin)
internal import Darwin

/// What the system knows of a TCP connection's way to its peer: whether what was sent has arrived there, whatever the peer makes of it.
///
/// A peer that's slow to answer, or to read, acknowledges all the same. One that's gone, or behind a network that is, doesn't, and nothing else tells of it for minutes.
public struct TransmissionState: Sendable {
    /// Bytes given to the socket that the peer hasn't acknowledged, those among them that weren't sent yet: a peer that doesn't read takes no more.
    public let unacknowledgedByteCount: Int
    /// Whether something has been sent that the peer should acknowledge (the time to send it again is set).
    public let isUnderWay: Bool
    /// Segments sent again, ever.
    public let retransmissionCount: UInt64
    /// The way there and back in nanoseconds, smoothed, and how much it varies: in whole milliseconds, 0 for less than one.
    public let roundTrip: UInt64, roundTripVariation: UInt64

    /// - Parameter descriptor: A TCP socket; `nil`, with `errno`, for any other, and if the system doesn't say.
    public init?(of descriptor: Int32) {
        var info = tcp_connection_info(), byteCount = socklen_t(MemoryLayout<tcp_connection_info>.size)
        // Unsafe: `getsockopt` writes the structure. Safe: it's the option's own, and the call is told its size.
        guard unsafe getsockopt(descriptor, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &byteCount) == 0 else { return nil }
        unacknowledgedByteCount = Int(info.tcpi_snd_sbbytes)
        isUnderWay = info.tcpi_rto != 0
        retransmissionCount = info.tcpi_txretransmitpackets
        roundTrip = UInt64(info.tcpi_srtt) * 1_000_000
        roundTripVariation = UInt64(info.tcpi_rttvar) * 1_000_000
    }
}
#endif
