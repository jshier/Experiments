public import Bytes

/// One end of a packet's way: an address, and for IPv6 the interface that it counts on, if it does.
public struct Endpoint: Hashable, Sendable {
    public var address: IPAddress
    /// The interface's name: `en0` in `fe80::1%en0`; empty for none.
    public var zone: [UInt8]

    public init(_ address: IPAddress, zone: [UInt8] = []) {
        self.address = address
        self.zone = zone
    }
}

/// What the system says about a packet that came.
public struct Envelope: Sendable {
    public var sender: Endpoint
    /// When it came, by the clock of ``PingSession/didSend(at:_:byteCount:failed:)``.
    public var arrival: UInt64
    /// The class it has in this system.
    public var trafficClass: Int32?
    /// What the header said, for IPv6: a socket gives the header itself only for IPv4.
    public var hopLimit: Int32?, headerTrafficClass: Int32?

    public init(from sender: Endpoint, arrival: UInt64, trafficClass: Int32? = nil, hopLimit: Int32? = nil, headerTrafficClass: Int32? = nil) {
        self.sender = sender
        self.arrival = arrival
        self.trafficClass = trafficClass
        self.hopLimit = hopLimit
        self.headerTrafficClass = headerTrafficClass
    }
}

extension [UInt8] {
    /// `1.2.3.4`, `::1`, `fe80::1%en0`; without an array of its own.
    package mutating func append(_ endpoint: Endpoint) {
        append(endpoint.address)
        guard !endpoint.zone.isEmpty else { return }
        append(0x25)
        self += endpoint.zone
    }

    mutating func append(_ address: IPAddress) {
        guard !address.isIPv4 else { return append(address: UInt32(truncatingIfNeeded: address.value)) }
        var text = InlineArray<48, UInt8>(repeating: 0)
        var span = text.mutableSpan
        var writer = AlignedBytesWriter(&span)
        // (45 bytes at most: it always fits.)
        do throws(BytesError) { try writer.write(address) } catch { return }
        let count = writer.byteCount
        for index in 0..<count { append(text[index]) }
    }
}
