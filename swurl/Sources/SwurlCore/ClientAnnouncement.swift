internal import Bytes
internal import BytesSockets
internal import Darwin
internal import HTTPBytes

/// `--haproxy-protocol`: a line in front of everything a connection says, by which a load balancer tells a server who's really asking
/// (HAProxy's PROXY protocol, version 1).
public struct ClientAnnouncement: Sendable, Equatable {
    /// `--haproxy-clientip`: the address to give for both ends, as it was written; `nil` for the connection's own.
    public var address: [UInt8]?

    public init(address: [UInt8]? = nil) { self.address = address }

    func line(for descriptor: Int32) -> [UInt8] {
        let own = SocketAddress.described(descriptor, peer: false), peer = SocketAddress.described(descriptor, peer: true)
        // (A Unix socket has no addresses.)
        guard !peer.address.isEmpty else { return [UInt8]("PROXY UNKNOWN\r\n".utf8) }
        let source = address.map { String(decoding: $0, as: UTF8.self) } ?? own.address, destination = address == nil ? peer.address : source
        let isIPv4 = IPAddress(ipv4: Array(source.utf8).span.bytes) != nil
        return [UInt8]("PROXY \(isIPv4 ? "TCP4" : "TCP6") \(source) \(destination) \(own.port) \(peer.port)\r\n".utf8)
    }
}

extension ConnectionOptions {
    /// `--ip-tos`: a number up to 255, or one of the names there are for them (RFC 2474, 2597, 3246, 5865, 8622, and those of 1981).
    public static func trafficClass(_ name: [UInt8]) -> Int32? {
        if let number = HTTPToken.decimal(name.span.bytes) { return number <= 255 ? Int32(number) : nil }
        // (In capitals only.)
        guard !name.contains(where: { UInt8(ascii: "a")...UInt8(ascii: "z") ~= $0 }) else { return nil }
        let name = String(decoding: name, as: UTF8.self)
        if let known = DifferentiatedServices.trafficClass(named: name) { return Int32(known) }
        return switch name {
        case "VOICE-ADMIT": 0xB0
        case "CE": 0x03
        case "ECT0", "LOWCOST", "MINCOST": 0x02
        case "ECT1": 0x01
        case "LE", "RELIABILITY": 0x04
        case "LOWDELAY": 0x10
        case "THROUGHPUT": 0x08
        default: nil
        }
    }

    func setTrafficClass(_ descriptor: Int32, _ family: Int32) {
        guard trafficClass > 0, family != AF_UNIX else { return }
        // (One that's refused isn't asked for, as curl has it.)
        SocketOptions.setTrafficClass(descriptor, family, trafficClass)
    }
}
