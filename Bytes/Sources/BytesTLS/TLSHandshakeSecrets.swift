import BytesCrypto

/// The stack that a handshake's steps use, signatures and certificates included: 40 KB, and some to spare. (`SecretScan` finds what a step leaves below it.)
package let handshakeStackDepth = 1 << 16

/// What a handshake knows that nobody else may, but for its shares' private keys: in one place, which clears itself. (`package` for the same reason as `TLSKeyShares`.)
package struct TLSHandshakeSecrets: BitwiseCopyable {
    var schedule: TLSKeySchedule?
    var clientHandshakeSecret: TLSSecret?
    var serverHandshakeSecret: TLSSecret?
    var clientApplicationSecret: TLSSecret?
    var serverApplicationSecret: TLSSecret?
    /// What protects early data: gone once the end of it is sent, or the handshake has failed.
    var earlySecret: TLSSecret?

    /// TLS 1.2's ECDHE secret, from ServerKeyExchange until the certificate is accepted.
    var sharedSecret12: TLSClientHandshake.SharedSecret?
    /// Each side's keys, from this side's last flight on.
    var clientKeys12: TLSTrafficKeys?
    var serverKeys12: TLSTrafficKeys?
    /// What both Finished are made from, until the server's has come.
    var masterSecret12: TLS12MasterSecret?

    mutating func setKeys12(serverRandom: InlineArray<32, UInt8>, clientRandom: InlineArray<32, UInt8>) {
        guard let keys = masterSecret12?.keys(clientRandom: clientRandom, serverRandom: serverRandom) else { return }
        (clientKeys12, serverKeys12) = (keys.client, keys.server)
    }
}
