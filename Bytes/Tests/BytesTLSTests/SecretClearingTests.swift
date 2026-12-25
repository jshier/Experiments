import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// What a connection leaves of its secrets where it was, whichever way it goes. (What's elsewhere in the process, stacks included, is `SecretScan`'s to find:
// Benchmarks/SecretScan.)

/// A connection in memory that outlives it.
private struct Place: ~Copyable {
    let connection = UnsafeMutablePointer<TLSClientConnection>.allocate(capacity: 1)

    init(_ connection: consuming TLSClientConnection) { self.connection.initialize(to: connection) }

    /// How many of `secret`'s 8-byte words are anywhere in it.
    ///
    /// - Parameter isGone: Not counting words that a field next to its padding could be by chance. Padding isn't written, so it can have some bytes of what was on the
    ///   stack when the structure was made there: up to seven, and an eighth that's a `Bool` or a small number.
    func count(of secret: TLSSecret, whenGone isGone: Bool = false) -> Int {
        let secret = secret.bytes
        let bytes = UnsafeRawBufferPointer(start: connection, count: MemoryLayout<TLSClientConnection>.size)
        var found = 0
        for word in 0..<(secret.byteCount / 8) {
            let word = secret.unsafeLoadUnaligned(fromByteOffset: word * 8, as: UInt64.self)
            if isGone, withUnsafeBytes(of: word, { $0.contains { $0 < 16 } }) { continue }
            found += (0...(bytes.count - 8)).count { bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self) == word }
        }
        return found
    }

    /// Ends the connection; the memory stays.
    func end() { connection.deinitialize(count: 1) }

    deinit { connection.deallocate() }
}

private extension TestServer {
    /// ServerHello and the flight after it, in records, for a ClientHello in one.
    mutating func answer(_ records: [UInt8]) throws -> [UInt8] {
        let hello = try serverHello(for: Array(records.dropFirst(5)))
        var sealing = TestRecords(serverHandshake!)
        return TestRecords.plain(.handshake, hello) + sealing.seal(Array(flight().joined()), .handshake)
    }
}

@Suite struct SecretClearingTests {
    /// Dropped at each point of the handshake: in the middle of it, nobody had said that it was over.
    @Test(arguments: [TLSCipherSuite.aes128GCMSHA256, .aes256GCMSHA384, .chaCha20Poly1305SHA256])
    func tls13(_ suite: TLSCipherSuite) throws {
        for isAccepted in [false, true] {
            var configuration = TLSClientConfiguration(serverName: "example.com")
            configuration.cipherSuites = [suite]
            configuration.keepsTrafficSecrets = true
            let place = Place(TLSClientConnection(configuration))
            var options = TestServer.Options()
            options.suite = suite
            var server = TestServer(options)
            var incoming = try server.answer(place.connection.pointee.written())
            _ = try place.connection.pointee.received(&incoming)
            #expect(place.connection.pointee.status == .certificateDecision)
            var secrets = [place.connection.pointee.secret(.handshake, .client)!, place.connection.pointee.secret(.handshake, .server)!]
            if isAccepted {
                try place.connection.pointee.acceptCertificate()
                #expect(place.connection.pointee.status == .connected)
                secrets += [place.connection.pointee.secret(.application, .client)!, place.connection.pointee.secret(.application, .server)!]
            }
            for secret in secrets {
                #expect(place.count(of: secret) > 0)
            }
            place.end()
            for secret in secrets {
                #expect(place.count(of: secret, whenGone: true) == 0)
            }
        }
    }

    /// Without `keepsTrafficSecrets`, the handshake's go when it's over, and the application's stay with what uses them.
    @Test func handshakeSecretsGoFirst() throws {
        let place = Place(TLSClientConnection(TLSClientConfiguration(serverName: "example.com")))
        var server = TestServer()
        var incoming = try server.answer(place.connection.pointee.written())
        _ = try place.connection.pointee.received(&incoming)
        let handshake = place.connection.pointee.secret(.handshake, .client)!
        #expect(place.count(of: handshake) > 0)
        try place.connection.pointee.acceptCertificate()
        #expect(place.count(of: handshake, whenGone: true) == 0)
        place.end()
    }

    @Test func refusal() throws {
        let place = Place(TLSClientConnection(TLSClientConfiguration(serverName: "example.com")))
        var server = TestServer()
        var incoming = try server.answer(place.connection.pointee.written())
        _ = try place.connection.pointee.received(&incoming)
        let secrets = [place.connection.pointee.secret(.handshake, .client)!, place.connection.pointee.secret(.handshake, .server)!]
        place.connection.pointee.rejectCertificate(.unknownCA)
        for secret in secrets {
            #expect(place.count(of: secret, whenGone: true) == 0)
        }
        place.end()
    }
}
