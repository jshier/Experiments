public import Bytes

// Several connections on one socket: a client's own connection ID, and the tokens by which a server says that it has forgotten a connection (RFC 9000, 5.1 and 10.3).
//
// The client gives out no other IDs than its first. So a server has none to change to, and one that says it retires one breaks the protocol.

public extension QUICClientConnection {
    /// Whose a server's datagram is, by ``QUICConfiguration/connectionID``: the ID of the packet it begins with. (All packets in one datagram are one connection's.)
    ///
    /// Anyone can send a datagram with any ID, and what's in it counts only once it authenticates: this says to whom to give it.
    ///
    /// - Returns: `nil` if it has none of 8 bytes. A stateless reset may have any: ``QUICResetTokens``.
    @inlinable
    static func connectionID(of datagram: RawSpan) -> UInt64? {
        guard datagram.byteCount >= 9 else { return nil }
        guard datagram.byte(at: 0) & 0x80 != 0 else { return UInt64(littleEndian: datagram.load(fromByteOffset: 1, as: UInt64.self)) }
        // A version and a length come before it.
        guard datagram.byteCount >= 14, datagram.byte(at: 5) == 8 else { return nil }
        return UInt64(littleEndian: datagram.load(fromByteOffset: 6, as: UInt64.self))
    }

    /// The tokens of the server's connection IDs, if they've changed since the last time: ask after receiving.
    mutating func takeResetTokens() -> QUICResetTokens? {
        guard hasNewResetTokens else { return nil }
        hasNewResetTokens = false
        // (Never more than two: `receiveNewConnectionID`.)
        return QUICResetTokens(first: peerIDs.first?.resetToken, second: peerIDs.count > 1 ? peerIDs[1].resetToken : nil)
    }
}

/// What a server that has forgotten a connection ends a datagram with, which otherwise looks like any and says nothing of whose it is.
public struct QUICResetTokens: Sendable {
    private var first: SIMD16<UInt8>, second: SIMD16<UInt8>
    private var hasFirst: Bool, hasSecond: Bool

    package init(first: SIMD16<UInt8>?, second: SIMD16<UInt8>?) {
        (self.first, self.second) = (first ?? .zero, second ?? .zero)
        (hasFirst, hasSecond) = (first != nil, second != nil)
    }

    /// Whether a datagram that names none of a socket's connections is this one's end. To be given to the connection then, which sees to it.
    ///
    /// It takes as long for a token that's nearly right as for any other.
    public func match(_ datagram: RawSpan) -> Bool {
        guard datagram.byteCount >= 21, datagram.byte(at: 0) & 0xC0 == 0x40 else { return false }
        let end = datagram.load(fromByteOffset: datagram.byteCount &- 16, as: SIMD16<UInt8>.self)
        return hasFirst && Self.areSame(end, first) || hasSecond && Self.areSame(end, second)
    }

    private static func areSame(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> Bool {
        let difference = bitCast(a ^ b, to: SIMD2<UInt64>.self)
        return difference[0] | difference[1] == 0
    }
}

extension QUICClientConnection {
    /// Whether these are the bytes of this side's ID, or none if it has none.
    func isOwnID(_ bytes: RawSpan) -> Bool {
        guard let connectionID = configuration.connectionID else { return bytes.isEmpty }
        return bytes.byteCount == 8 && UInt64(littleEndian: bytes.load(fromByteOffset: 0, as: UInt64.self)) == connectionID
    }
}
