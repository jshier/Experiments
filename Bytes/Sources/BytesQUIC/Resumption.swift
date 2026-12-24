public import BytesTLS

// What a connection leaves for the next one to the same server: session tickets (RFC 9001, 4.6) and address tokens (RFC 9000, 8.1.3).

public extension QUICClientConnection {
    /// The longest token kept: a longer one leaves no room for the ClientHello in 1,200 bytes. A local limit.
    internal static var maximumTokenByteCount: Int { 1000 }

    /// Whether the handshake resumed a session: ``certificateChain`` is then the one the session began with, and `.certificateDecision` never came.
    var isResumed: Bool { tls.isResumed }

    /// Whether the server has given tickets that nobody has taken yet.
    var hasTickets: Bool { tls.hasTickets }

    /// The tickets the server has given since the last time, if ``TLSClientConfiguration/requestsTickets`` was set: ask after receiving. They're of use over QUIC only.
    ///
    /// - Parameter now: The time, for their age: by any clock that doesn't go back, the connection's or another.
    mutating func takeTickets(at now: UInt64) -> [TLSSessionTicket] { tls.takeTickets(at: now) }

    /// Whether the server has given a token that nobody has taken yet.
    var hasAddressToken: Bool { !newToken.isEmpty }

    /// The newest token the server has given for ``QUICConfiguration/addressToken`` of one later connection to it, or an empty one.
    mutating func takeAddressToken() -> [UInt8] {
        var token: [UInt8] = []
        swap(&token, &newToken)
        return token
    }
}
