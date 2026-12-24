import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

/// A client that offers fewer groups or suites than it has, in an order of its own.
@Suite struct OfferTests {
    /// The groups offered, the shares sent, and, for each group, the handshake with a server that wants it.
    @Test(arguments: [
        ([.x25519MLKEM768, .x25519], [.x25519MLKEM768, .x25519]), ([.x25519MLKEM768, .secp256r1], [.x25519MLKEM768]), ([.x25519, .x25519MLKEM768], [.x25519]),
        ([.secp521r1, .x25519], [.secp521r1]), ([.secp384r1], [.secp384r1]), ([.secp256r1, .secp384r1, .x25519MLKEM768], [.secp256r1]),
    ] as [([TLSNamedGroup], [TLSNamedGroup])]) func groups(_ offered: [TLSNamedGroup], _ shared: [TLSNamedGroup]) throws {
        var configuration = TLSClientConfiguration(serverName: "example.com")
        configuration.keyExchangeGroups = offered
        for group in TLSNamedGroup.allCases {
            var client = TLSClientHandshake(configuration)
            let hello = client.takeOutput(at: .initial)
            #expect(try Set(TestServer.Offer(hello).shares.keys) == Set(shared.map(\.rawValue)))
            var options = TestServer.Options()
            options.group = group
            var server = TestServer(options)
            guard offered.contains(group) else {
                // Asked for one that wasn't offered.
                let retry = try server.helloRetryRequest(for: hello)
                #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(retry, at: .initial) }
                continue
            }
            if shared.contains(group) {
                try client.receive(server.serverHello(for: hello), at: .initial)
            } else {
                try client.receive(server.helloRetryRequest(for: hello), at: .initial)
                let second = client.takeOutput(at: .initial)
                #expect(try Array(TestServer.Offer(second).shares.keys) == [group.rawValue])
                try client.receive(server.serverHello(for: second), at: .initial)
            }
            #expect(client.secret(.handshake, .client)?.array == server.clientHandshake?.array)
        }
    }

    @Test func suites() throws {
        var configuration = TLSClientConfiguration(serverName: "example.com")
        configuration.cipherSuites = [.aes256GCMSHA384]
        configuration.tls12CipherSuites = [.ecdheRSAWithAES128GCMSHA256]
        for suite in TLSCipherSuite.allCases {
            var client = TLSClientHandshake(configuration), options = TestServer.Options()
            options.suite = suite
            var server = TestServer(options)
            let hello = try server.serverHello(for: client.takeOutput(at: .initial))
            if suite == .aes256GCMSHA384 { try client.receive(hello, at: .initial) } else {
                #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(hello, at: .initial) }
            }
        }
        for suite in TLS12CipherSuite.allCases {
            var client = TLSClientHandshake(configuration), options = TLS12TestServer.Options()
            options.suite = suite
            var server = TLS12TestServer(options)
            let hello = try server.serverHello(for: client.takeOutput(at: .initial))
            if suite == .ecdheRSAWithAES128GCMSHA256 { try client.receive(hello, at: .initial) } else {
                #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(hello, at: .initial) }
            }
        }
    }
}
