import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// TLS 1.2, as TLS 1.3's tests do it: against the tests' server for every suite, group, and signature; every message changed,
// cut, dropped, repeated, and reordered; each rule broken with its alert expected; then the same over records.

private func offering(_ minimum: TLSVersion = .tls1_2, _ maximum: TLSVersion = .tls1_3) -> TLSClientConfiguration {
    TLSClientConfiguration(serverName: "example.com", applicationProtocols: [Array("h2".utf8), Array("http/1.1".utf8)],
                           minimumVersion: minimum, maximumVersion: maximum)
}

/// A client whose random values come from a fixed seed: it sends the same every time, but for a P-384 key.
private func makeClient(_ configuration: TLSClientConfiguration = offering()) -> TLSClientHandshake {
    var generator = SplitMix64(seed: 0x12_C11E)
    return TLSClientHandshake(configuration, using: &generator)
}

/// Where ServerHello's extensions start: after the version, random, 4-byte session ID, suite, and compression.
private let serverHelloExtensions = 2 + 32 + 1 + 4 + 2 + 1

/// The options with a message's body changed by `edit`.
private func editing(_ type: TLSHandshakeType, _ options: TLS12TestServer.Options = .init(), _ edit: @escaping @Sendable (inout [UInt8]) -> Void) -> TLS12TestServer.Options {
    var options = options
    options.edit = { edited, message in
        guard edited == type else { return }
        var body = Array(message.dropFirst(4))
        edit(&body)
        message = []
        message.appendMessage(type) { $0 += body }
    }
    return options
}

/// ServerHello with these extensions in place of its own.
private func extensions(_ list: [(UInt16, [UInt8])]) -> TLS12TestServer.Options {
    editing(.serverHello) { body in
        body.removeSubrange(serverHelloExtensions...)
        body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { block in
            for (type, contents) in list {
                block.appendExtension(type) { $0 += contents }
            }
        }
    }
}

/// The error a whole handshake with a server of these options ends in, or nil if it completes.
private func outcome(_ options: TLS12TestServer.Options, _ configuration: TLSClientConfiguration = offering()) throws -> TLSClientError? {
    var client = makeClient(configuration), server = TLS12TestServer(options)
    do {
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        for message in server.flight() {
            try client.receive(message, at: .initial)
        }
        #expect(client.status == .certificateDecision)
        try client.acceptCertificate()
        try server.takeKeyExchange(client.takeOutput(at: .initial))
        let isAccepted = server.accepts(client.takeOutput(at: .handshake))
        #expect(isAccepted)
        try client.receive(server.finished(), at: .handshake)
    } catch let error as TLSClientError {
        #expect(client.status == .failed)
        #expect(throws: error) { try client.receive([1], at: .initial) }
        #expect(client.takeOutput(at: .handshake).isEmpty)
        return error
    }
    #expect(client.status == .complete)
    return nil
}

@Suite struct TLS12ClientHandshakeTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let suite: TLS12CipherSuite, group: TLSNamedGroup, identity: ServerIdentity.Kind, scheme: TLSSignatureScheme
        var testDescription: String { "\(suite) \(group) \(identity) \(scheme)" }

        var options: TLS12TestServer.Options {
            var options = TLS12TestServer.Options()
            (options.suite, options.group, options.identity, options.scheme) = (suite, group, identity, scheme)
            return options
        }

        static func isECDSA(_ scheme: TLSSignatureScheme) -> Bool { scheme == .ecdsaP256SHA256 || scheme == .ecdsaP384SHA384 || scheme == .ecdsaP521SHA512 || scheme == .ed25519 }

        /// Every suite with every group, then every scheme with every kind of key that signs with it: an ECDSA key signs with
        /// either hash, whatever its curve, and the RSA key in either padding.
        static let all: [Case] = TLS12CipherSuite.allCases.flatMap { suite in
            TLSNamedGroup.allCases.filter { $0 != .x25519MLKEM768 }.map { group in
                Case(suite: suite, group: group, identity: suite.isECDSA ? .p256 : .rsaSHA256, scheme: suite.isECDSA ? .ecdsaP256SHA256 : .rsaPSSSHA256)
            }
        } + TLSSignatureScheme.allCases.flatMap { scheme in
            (scheme == .ed25519 ? [ServerIdentity.Kind.ed25519] : isECDSA(scheme) ? [.p256, .p384, .p521] : scheme.isForPSSKey ? [.rsaPSSKeySHA256] : [.rsaSHA256]).map { identity in
                Case(suite: isECDSA(scheme) ? .ecdheECDSAWithAES256GCMSHA384 : .ecdheRSAWithAES256GCMSHA384, group: .x25519, identity: identity, scheme: scheme)
            }
        }
    }

    @Test(arguments: Case.all) func completes(_ test: Case) throws {
        for (requestsCertificate, hasExtendedMasterSecret) in [(false, true), (true, false)] {
            var options = test.options
            (options.requestsCertificate, options.hasExtendedMasterSecret) = (requestsCertificate, hasExtendedMasterSecret)
            options.applicationProtocol = "http/1.1"
            var client = makeClient(), server = TLS12TestServer(options)
            try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
            #expect(client.version == .tls1_2 && client.tls12CipherSuite == test.suite && client.cipherSuite == nil)
            for message in server.flight() {
                #expect(client.status == .negotiating)
                try client.receive(message, at: .initial)
            }
            // Nothing is sent before the certificate is judged.
            #expect(client.status == .certificateDecision)
            #expect(client.certificateChain == [ServerIdentity.all[test.identity]!.certificate, [0x30, 0x00]])
            #expect(client.takeOutput(at: .initial).isEmpty)
            #expect(client.takeOutput(at: .handshake).isEmpty)
            #expect(client.expectsChangeCipherSpec == false)
            try client.acceptCertificate()
            #expect(client.status == .negotiating && client.expectsChangeCipherSpec)
            try server.takeKeyExchange(client.takeOutput(at: .initial))
            let isAccepted = server.accepts(client.takeOutput(at: .handshake))
            #expect(isAccepted)
            try client.receive(server.finished(), at: .handshake)
            #expect(client.status == .complete)
            #expect(client.applicationProtocol == Array("http/1.1".utf8))
            for level in TLSEncryptionLevel.allCases {
                #expect(client.secret(level, .client) == nil && client.secret(level, .server) == nil)
                #expect(client.takeOutput(at: level).isEmpty)
            }
        }
    }

    // MARK: ClientHello

    @Test func clientHello() throws {
        let suites12: [UInt16] = [0xC02B, 0xC02C, 0xC02F, 0xC030, 0xCCA8, 0xCCA9]
        var client = makeClient()
        let both = try TestServer.Offer(client.takeOutput(at: .initial))
        #expect(both.suites.prefix(3).sorted() == [0x1301, 0x1302, 0x1303] && both.suites.dropFirst(3).sorted() == suites12)
        #expect(both[TLSExtensionType.supportedVersions] == [4, 3, 4, 3, 3])
        #expect(both[TLSExtensionType.extendedMasterSecret] == [])
        #expect(both[TLSExtensionType.renegotiationInfo] == [0])
        #expect(both[TLSExtensionType.ecPointFormats] == [1, 0])
        // TLS 1.2 only: nothing of 1.3's.
        var older = makeClient(offering(.tls1_2, .tls1_2))
        let old = try TestServer.Offer(older.takeOutput(at: .initial))
        #expect(old.suites.sorted() == suites12 && old.sessionID.isEmpty && old.shares.isEmpty)
        #expect(old.extensions.map(\.type) == [0, 10, 13, 23, 0xFF01, 11, 16])
        // TLS 1.3 only, and QUIC, whatever its configuration says: nothing of 1.2's.
        var quic = offering()
        quic.quicTransportParameters = [1, 0]
        var quicOnlyOlder = quic
        quicOnlyOlder.maximumVersion = .tls1_2
        for configuration in [offering(.tls1_3), quic, quicOnlyOlder] {
            var newer = makeClient(configuration)
            let new = try TestServer.Offer(newer.takeOutput(at: .initial))
            #expect(new.suites.sorted() == [0x1301, 0x1302, 0x1303])
            #expect(new[TLSExtensionType.supportedVersions] == [2, 3, 4])
            for type in [TLSExtensionType.extendedMasterSecret, TLSExtensionType.renegotiationInfo, TLSExtensionType.ecPointFormats] {
                #expect(new[type] == nil)
            }
            #expect(try outcome(.init(), configuration) == .unsupportedServerVersion)
        }
    }

    // MARK: Rules

    struct Rule: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let options: TLS12TestServer.Options
        let error: TLSClientError?
        var configuration = offering()

        init(_ description: String, _ options: TLS12TestServer.Options, _ alert: TLSAlert?) {
            (testDescription, self.options, error) = (description, options, alert.map { .failed($0) })
        }

        init(_ description: String, _ options: TLS12TestServer.Options, error: TLSClientError?, _ configuration: TLSClientConfiguration = offering()) {
            (testDescription, self.options, self.error, self.configuration) = (description, options, error, configuration)
        }
    }

    static let rsa: TLS12TestServer.Options = {
        var options = TLS12TestServer.Options()
        (options.suite, options.identity, options.scheme) = (.ecdheRSAWithAES128GCMSHA256, .rsaSHA256, .rsaPSSSHA256)
        return options
    }()

    static let serverHelloRules: [Rule] = {
        func change(_ index: Int, _ value: UInt8) -> TLS12TestServer.Options { editing(.serverHello) { $0[index] = value } }
        func suite(_ high: UInt8, _ low: UInt8) -> TLS12TestServer.Options { editing(.serverHello) { $0.replaceSubrange(39..<41, with: [high, low]) } }
        func suffix(_ last: UInt8) -> TLS12TestServer.Options {
            var options = TLS12TestServer.Options()
            options.randomSuffix = Array("DOWNGRD".utf8) + [last]
            return options
        }
        let secure: (UInt16, [UInt8]) = (0xFF01, [0])
        let older = offering(.tls1_2, .tls1_2)
        return [
            Rule("as it should be", .init(), nil),
            Rule("downgraded from TLS 1.3", suffix(1), .illegalParameter),
            Rule("downgraded from TLS 1.2", suffix(0), .illegalParameter),
            Rule("a mark that isn't one", suffix(2), nil),
            Rule("downgraded, and an older version", editing(.serverHello, suffix(0)) { $0[1] = 2 }, .illegalParameter),
            // A server with TLS 1.3 says so to a client that offers 1.2 only: rightly.
            Rule("TLS 1.3's mark, not offered", suffix(1), error: nil, older),
            Rule("TLS 1.1's mark, 1.3 not offered", suffix(0), error: .failed(.illegalParameter), older),
            Rule("TLS 1.3 chosen, not offered", extensions([(43, [3, 4]), secure]), error: .failed(.unsupportedExtension), older),
            Rule("TLS 1.1", change(1, 2), error: .unsupportedServerVersion),
            Rule("SSL 3", change(1, 0), error: .unsupportedServerVersion),
            Rule("supported_versions of TLS 1.2", extensions([(43, [3, 3]), secure]), .illegalParameter),
            Rule("the session ID sent", editing(.serverHello) { body in
                var generator = SplitMix64(seed: 0x12_C11E)
                var client = TLSClientHandshake(offering(), using: &generator)
                let session = try! TestServer.Offer(client.takeOutput(at: .initial)).sessionID
                body.replaceSubrange(34..<39, with: [32] + session)
            }, .illegalParameter),
            Rule("no session ID", editing(.serverHello) { $0.replaceSubrange(34..<39, with: [0]) }, nil),
            Rule("a session ID too long", editing(.serverHello) { $0.replaceSubrange(34..<39, with: [33] + [UInt8](repeating: 1, count: 33)) }, .decodeError),
            Rule("compression", change(41, 1), .illegalParameter),
            Rule("HelloRetryRequest's random", editing(.serverHello) { $0.replaceSubrange(2..<34, with: TLSClientHandshake.helloRetryRequestRandom.bytes) },
                 .illegalParameter),
            // Not offered: static RSA, static ECDH, anonymous ECDH, CBC, finite field Diffie–Hellman, and TLS 1.3's.
            Rule("TLS_RSA_WITH_AES_128_GCM_SHA256", suite(0x00, 0x9C), .illegalParameter),
            Rule("TLS_RSA_WITH_AES_128_CBC_SHA", suite(0x00, 0x2F), .illegalParameter),
            Rule("TLS_ECDH_ECDSA_WITH_AES_128_GCM_SHA256", suite(0xC0, 0x2D), .illegalParameter),
            Rule("TLS_ECDH_anon_WITH_AES_128_CBC_SHA", suite(0xC0, 0x18), .illegalParameter),
            Rule("TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256", suite(0xC0, 0x27), .illegalParameter),
            Rule("TLS_DHE_RSA_WITH_AES_128_GCM_SHA256", suite(0x00, 0x9E), .illegalParameter),
            Rule("TLS_NULL_WITH_NULL_NULL", suite(0, 0), .illegalParameter),
            Rule("TLS_AES_128_GCM_SHA256", suite(0x13, 0x01), .illegalParameter),
            Rule("no extensions", editing(.serverHello) { $0.removeSubrange(serverHelloExtensions...) }, .handshakeFailure),
            Rule("no secure renegotiation", extensions([(23, [])]), .handshakeFailure),
            Rule("renegotiation_info of a renegotiation", extensions([(0xFF01, [1, 9])]), .handshakeFailure),
            Rule("renegotiation_info empty", extensions([(0xFF01, [])]), .handshakeFailure),
            Rule("renegotiation_info twice", extensions([secure, secure]), .illegalParameter),
            Rule("extended_master_secret with contents", extensions([secure, (23, [0])]), .decodeError),
            Rule("server_name acknowledged", extensions([secure, (0, []), (23, [])]), nil),
            Rule("server_name with contents", extensions([secure, (0, [1])]), .decodeError),
            Rule("point formats without uncompressed", extensions([secure, (11, [1, 1])]), .illegalParameter),
            Rule("no point formats", extensions([secure, (11, [0])]), .illegalParameter),
            Rule("point formats cut", extensions([secure, (11, [2, 0])]), .decodeError),
            Rule("supported_groups", extensions([secure, (10, [0, 2, 0, 0x1D]), (23, [])]), nil),
            Rule("ALPN not offered", extensions([secure, (16, [0, 3, 2, 0x68, 0x33])]), .illegalParameter),
            Rule("ALPN twice in one", extensions([secure, (16, [0, 6, 2, 0x68, 0x32, 2, 0x68, 0x32])]), .decodeError),
            Rule("key_share", extensions([secure, (51, [])]), .illegalParameter),
            Rule("signature_algorithms", extensions([secure, (13, [])]), .illegalParameter),
            Rule("a session ticket, not offered", extensions([secure, (35, [])]), .unsupportedExtension),
            Rule("encrypt_then_mac, not offered", extensions([secure, (22, [])]), .unsupportedExtension),
            Rule("status_request, not offered", extensions([secure, (5, [])]), .unsupportedExtension),
            Rule("bytes after the extensions", editing(.serverHello) { $0.append(0) }, .decodeError),
        ]
    }()

    @Test(arguments: serverHelloRules) func serverHello(_ rule: Rule) throws {
        // (The mark is looked for in the random as sent; the server signs with the one it meant.)
        #expect(try outcome(rule.options, rule.configuration) == rule.error)
    }

    static let flightRules: [Rule] = {
        func certificate(_ entries: @escaping @Sendable (inout [UInt8]) -> Void) -> TLS12TestServer.Options {
            editing(.certificate) { body in
                body = []
                body.append(sectionPrefixedBy: Byte3.self, .bigEndian, entries)
            }
        }
        func exchange(_ options: TLS12TestServer.Options = .init(), _ edit: @escaping @Sendable (inout [UInt8]) -> Void) -> TLS12TestServer.Options {
            editing(.serverKeyExchange, options, edit)
        }
        func request(_ body: [UInt8]) -> TLS12TestServer.Options {
            var options = TLS12TestServer.Options()
            options.requestsCertificate = true
            return editing(.certificateRequest, options) { $0 = body }
        }
        var rsaCertificate = TLS12TestServer.Options()
        rsaCertificate.identity = .rsaSHA256
        rsaCertificate.scheme = .rsaPSSSHA256
        var ecdsaCertificate = TLS12TestServer.Options()
        ecdsaCertificate.suite = .ecdheRSAWithAES128GCMSHA256
        var p256 = TLS12TestServer.Options()
        p256.group = .secp256r1
        return [
            Rule("no certificates", certificate { _ in }, .decodeError),
            Rule("an empty certificate", certificate { $0 += [0, 0, 0] }, .decodeError),
            Rule("33 certificates", certificate { list in
                for _ in 0..<33 {
                    list += [0, 0, 1, 0]
                }
            }, .badCertificate),
            Rule("not a certificate", certificate { $0 += [0, 0, 2, 0x30, 0] }, .badCertificate),
            Rule("bytes after the certificates", editing(.certificate) { $0.append(0) }, .decodeError),
            Rule("an RSA certificate for an ECDSA suite", rsaCertificate, .illegalParameter),
            Rule("an ECDSA certificate for an RSA suite", ecdsaCertificate, .illegalParameter),
            Rule("explicit curve parameters", exchange { $0[0] = 1 }, .illegalParameter),
            Rule("a group not offered", exchange { $0[2] = 0x19 }, .illegalParameter),
            Rule("the hybrid group, TLS 1.3's", exchange { $0.replaceSubrange(1..<3, with: [0x11, 0xEC]) }, .illegalParameter),
            Rule("a key of another group's length", exchange { $0[2] = 0x17 }, .illegalParameter),
            Rule("an empty key", exchange { $0.replaceSubrange(3..<36, with: [0]) }, .illegalParameter),
            Rule("another key than the one signed", exchange { $0[10] ^= 1 }, .decryptError),
            Rule("a wrong signature", exchange { $0[$0.count - 1] ^= 1 }, .decryptError),
            Rule("an empty signature", exchange { $0.replaceSubrange(38..., with: [0, 0]) }, .decryptError),
            Rule("no signature", exchange { $0.removeSubrange(36...) }, .decodeError),
            Rule("bytes after the signature", exchange { $0.append(0) }, .decodeError),
            Rule("another hash than the one signed with", exchange { $0[36] = 5 }, .decryptError),
            Rule("ECDSA with SHA-1", exchange { $0.replaceSubrange(36..<38, with: [2, 3]) }, .illegalParameter),
            Rule("RSA's scheme for an ECDSA key", exchange { $0.replaceSubrange(36..<38, with: [8, 4]) }, .illegalParameter),
            Rule("ECDSA's scheme for an RSA key", exchange(rsa) { $0.replaceSubrange(36..<38, with: [4, 3]) }, .illegalParameter),
            Rule("PKCS #1's scheme for a PSS signature", exchange(rsa) { $0.replaceSubrange(36..<38, with: [4, 1]) }, .decryptError),
            Rule("RSA with SHA-1", exchange(rsa) { $0.replaceSubrange(36..<38, with: [2, 1]) }, .illegalParameter),
            Rule("a compressed point's form", exchange(p256) { $0[4] = 2 }, .decryptError),
            Rule("CertificateRequest", request([1, 64, 0, 2, 4, 3, 0, 0]), nil),
            Rule("CertificateRequest without types", request([0, 0, 2, 4, 3, 0, 0]), .decodeError),
            Rule("CertificateRequest without algorithms", request([1, 64, 0, 0, 0, 0]), .decodeError),
            Rule("CertificateRequest with half an algorithm", request([1, 64, 0, 3, 4, 3, 4, 0, 0]), .decodeError),
            Rule("CertificateRequest with an empty name", request([1, 64, 0, 2, 4, 3, 0, 2, 0, 0]), .decodeError),
            Rule("CertificateRequest cut", request([1, 64, 0, 2, 4, 3, 0]), .decodeError),
            Rule("ServerHelloDone with contents", editing(.serverHelloDone) { $0.append(0) }, .decodeError),
            Rule("a wrong Finished", editing(.finished) { $0[0] ^= 1 }, .decryptError),
            Rule("a short Finished", editing(.finished) { $0.removeLast() }, .decodeError),
            Rule("a long Finished", editing(.finished) { $0.append(0) }, .decodeError),
            Rule("an empty Finished", editing(.finished) { $0 = [] }, .decodeError),
        ]
    }()

    @Test(arguments: flightRules) func flight(_ rule: Rule) throws { #expect(try outcome(rule.options) == rule.error) }

    /// Public keys that are signed, and aren't any: refused once the signature is checked, before the caller is asked.
    @Test func badPublicKeys() throws {
        for (group, key) in [
            (.x25519, [UInt8](repeating: 0, count: 32)), // The all-zero secret (RFC 8422, 5.11).
            (.secp256r1, [4] + [UInt8](repeating: 1, count: 64)), (.secp256r1, [2] + [UInt8](repeating: 1, count: 64)),
            (.secp384r1, [4] + [UInt8](repeating: 1, count: 96)),
        ] as [(TLSNamedGroup, [UInt8])] {
            var client = makeClient(), server = TLS12TestServer()
            try client.receive(server.serverHello(for: client.takeOutput(at: .initial)) + server.certificate(), at: .initial)
            let message = server.serverKeyExchange(parameters: [3, 0, UInt8(group.rawValue), UInt8(key.count)] + key)
            #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(message, at: .initial) }
        }
    }

    /// The signature covers both randoms: one over others, a replay from another connection, is refused.
    @Test func signedRandoms() throws {
        for change in 0..<3 {
            var client = makeClient(), server = TLS12TestServer()
            try client.receive(server.serverHello(for: client.takeOutput(at: .initial)) + server.certificate(), at: .initial)
            var signed = server.clientRandom.bytes + server.serverRandom.bytes + server.parameters
            switch change {
            case 0: signed[0] ^= 1
            case 1: signed[63] ^= 1
            default: signed.removeFirst(64)
            }
            let message = server.serverKeyExchange(signed: signed)
            #expect(throws: TLSClientError.failed(.decryptError)) { try client.receive(message, at: .initial) }
        }
    }

    @Test func refusedCertificate() throws {
        var client = makeClient(), server = TLS12TestServer()
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)) + Array(server.flight().joined()), at: .initial)
        client.rejectCertificate(.unknownCA)
        #expect(client.status == .failed && !client.expectsChangeCipherSpec)
        #expect(client.takeOutput(at: .initial).isEmpty)
        #expect(client.takeOutput(at: .handshake).isEmpty)
        #expect(throws: TLSClientError.failed(.unknownCA)) { try client.receive([20], at: .handshake) }
    }

    // MARK: Order

    /// Every order of the server's messages but the right one, and every one of them left out or sent twice.
    @Test func orders() throws {
        func permutations(_ items: [Int]) -> [[Int]] {
            guard items.count > 1 else { return [items] }
            return items.indices.flatMap { index in
                var rest = items
                let item = rest.remove(at: index)
                return permutations(rest).map { [item] + $0 }
            }
        }
        // ServerHello, Certificate, ServerKeyExchange, CertificateRequest, ServerHelloDone.
        let right = [0, 1, 2, 3, 4]
        var orders = permutations(right).filter { $0 != right }
        for index in right {
            orders.append(right.filter { $0 != index })
            orders.append(right.flatMap { $0 == index ? [$0, $0] : [$0] })
        }
        var options = TLS12TestServer.Options()
        options.requestsCertificate = true
        let messages = try Recording(options).messages
        for order in orders {
            var client = makeClient()
            var error: TLSClientError?
            do throws(TLSClientError) {
                for index in order {
                    try client.receive(messages[index].bytes, at: .initial)
                }
            } catch let failure {
                error = failure
            }
            // CertificateRequest is optional: left out, Finished shows it. ServerHelloDone left out is waited for.
            let expected: TLSClientError? = order == [0, 1, 2, 4] || order == [0, 1, 2, 3] ? nil : .failed(.unexpectedMessage)
            #expect(error == expected, "\(order)")
            guard order == [0, 1, 2, 4] else {
                #expect(client.status != .certificateDecision)
                continue
            }
            try client.acceptCertificate()
            #expect(throws: TLSClientError.failed(.decryptError)) { try client.receive(messages[5].bytes, at: .handshake) }
        }
        #expect(orders.count == 119 + 10)
    }

    /// In every state, every type of message that can't come then (HelloRequest, a ticket, and CertificateStatus among them),
    /// and every level but its own.
    @Test(arguments: [
        (0, [.certificate]), (1, [.serverKeyExchange]), (2, [.certificateRequest, .serverHelloDone]), (3, [.serverHelloDone]), (4, []), (5, [.finished]), (6, []),
    ] as [(Int, [TLSHandshakeType])])
    func typesAndLevels(taken: Int, expected: [TLSHandshakeType]) throws {
        var options = TLS12TestServer.Options()
        options.requestsCertificate = true
        let messages = try Recording(options).messages
        func at(_ body: (inout TLSClientHandshake) throws -> Void) throws {
            var client = makeClient()
            // ServerHello, and as many of its flight; the certificate accepted after the fourth.
            for message in messages.prefix(1 + min(taken, 4)) {
                try client.receive(message.bytes, at: .initial)
            }
            if taken > 4 { try client.acceptCertificate() }
            if taken > 5 { try client.receive(messages[5].bytes, at: .handshake) }
            #expect(client.expectsChangeCipherSpec == (taken == 5))
            try body(&client)
        }
        let level: TLSEncryptionLevel = taken < 5 ? .initial : taken == 5 ? .handshake : .application
        for type in TLSHandshakeType.allCases.map(\.rawValue) + [3, 22, 99, 255] where !expected.contains(where: { $0.rawValue == type }) {
            try at { client in
                #expect(throws: TLSClientError.failed(.unexpectedMessage), "\(type) after \(taken)") { try client.receive([type], at: level) }
            }
        }
        for wrong in TLSEncryptionLevel.allCases where wrong != level {
            try at { client in
                #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive([expected.first?.rawValue ?? 20], at: wrong) }
            }
        }
    }

    /// Lengths past what's taken are refused from the header.
    @Test func hugeLengths() throws {
        var client = makeClient(), server = TLS12TestServer()
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        #expect(throws: TLSClientError.failed(.decodeError)) { try client.receive([11, 0x02, 0x00, 0x01], at: .initial) }
        var other = makeClient(), second = TLS12TestServer()
        try other.receive(second.serverHello(for: other.takeOutput(at: .initial)) + second.certificate(), at: .initial)
        #expect(throws: TLSClientError.failed(.decodeError)) { try other.receive([12, 0x01, 0x00, 0x01], at: .initial) }
        var last = makeClient(), third = TLS12TestServer()
        try last.receive(third.serverHello(for: last.takeOutput(at: .initial)) + third.certificate() + third.serverKeyExchange(), at: .initial)
        #expect(throws: TLSClientError.failed(.decodeError)) { try last.receive([14, 0, 0, 1], at: .initial) }
    }

    // MARK: Changed and cut messages

    /// The server's messages for the client of the fixed seed, which answers the same every time.
    struct Recording {
        var messages: [(level: TLSEncryptionLevel, bytes: [UInt8])] = []

        init(_ options: TLS12TestServer.Options) throws {
            var client = makeClient(), server = TLS12TestServer(options)
            messages = try [(.initial, server.serverHello(for: client.takeOutput(at: .initial)))]
            messages += server.flight().map { (.initial, $0) }
            for message in messages {
                try client.receive(message.bytes, at: .initial)
            }
            try client.acceptCertificate()
            try server.takeKeyExchange(client.takeOutput(at: .initial))
            let isAccepted = server.accepts(client.takeOutput(at: .handshake))
            #expect(isAccepted)
            messages.append((.handshake, server.finished()))
        }

        func play() -> (error: TLSClientError?, isComplete: Bool, isWaiting: Bool) {
            var client = makeClient()
            do throws(TLSClientError) {
                for message in messages {
                    try client.feed(message.bytes, at: message.level)
                }
                return (nil, client.status == .complete, client.hasPartialMessage)
            } catch {
                return (error, false, false)
            }
        }
    }

    static let shards = TLSClientHandshakeTests.shards

    @Test(arguments: [false, true]) func bytesChanged(isRSA: Bool) throws { try Self.everyByteChanged(isRSA: isRSA, shard: 0) }
    @Test func lengths() throws { try Self.everyLength(shard: 0) }

    private static func options(isRSA: Bool) -> TLS12TestServer.Options {
        var options = isRSA ? rsa : TLS12TestServer.Options()
        (options.requestsCertificate, options.applicationProtocol) = (true, "h2")
        return options
    }

    /// Every byte of every message changed: never a trap, never a completed handshake.
    static func everyByteChanged(isRSA: Bool, shard: Int) throws {
        // (Without the extended master secret, the transcript still covers everything: Finished does.)
        var options = options(isRSA: isRSA)
        options.hasExtendedMasterSecret = !isRSA
        let recording = try Recording(options)
        #expect(recording.play().isComplete)
        var position = 0
        for index in recording.messages.indices {
            for offset in recording.messages[index].bytes.indices {
                position += 1
                guard position % shards == shard else { continue }
                for change: UInt8 in [0x01, 0x80] {
                    var changed = recording
                    changed.messages[index].bytes[offset] ^= change
                    let end = changed.play()
                    #expect(!end.isComplete && (end.error != nil || end.isWaiting), "message \(index) byte \(offset) ^ \(change): \(end)")
                }
            }
        }
    }

    /// Every message cut at every length, with its header saying so and without.
    static func everyLength(shard: Int) throws {
        let recording = try Recording(options(isRSA: false))
        var position = 0
        for index in recording.messages.indices {
            let whole = recording.messages[index].bytes
            for count in 0..<whole.count {
                position += 1
                guard position % shards == shard else { continue }
                var cut = recording
                cut.messages[index].bytes = Array(whole.prefix(count))
                let end = cut.play()
                #expect(!end.isComplete && (end.error != nil || end.isWaiting || count == 0), "message \(index), \(count) bytes: \(end)")
                guard count >= 4 else { continue }
                cut.messages[index].bytes = []
                cut.messages[index].bytes.appendMessage(TLSHandshakeType(rawValue: whole[0])!) { $0 += whole[4..<count] }
                #expect(cut.play().error != nil, "message \(index), a body of \(count - 4) bytes")
            }
        }
    }

    /// The flight in pieces of every size, a byte at a time included, messages split and shared between records.
    @Test func inPieces() throws {
        for size in [1, 2, 3, 5, 7, 64, 255, 4_096] {
            var client = makeClient(), server = TLS12TestServer()
            let bytes = try server.serverHello(for: client.takeOutput(at: .initial)) + Array(server.flight().joined())
            for start in stride(from: 0, to: bytes.count, by: size) {
                try client.receive(Array(bytes[start..<min(start + size, bytes.count)]), at: .initial)
            }
            #expect(client.status == .certificateDecision)
        }
    }
}

// MARK: - Over records

/// The server's end of a connection.
private struct Peer {
    var server: TLS12TestServer
    var reading: TLS12TestRecords?
    var writing: TLS12TestRecords?

    init(_ options: TLS12TestServer.Options = .init()) { server = TLS12TestServer(options) }

    /// The server's first flight for a ClientHello record, `size` bytes of messages a record.
    mutating func answer(_ records: [UInt8], perRecord size: Int = 1 << 14) throws -> [UInt8] {
        #expect(records.starts(with: [22, 3, 1]))
        let messages = try server.serverHello(for: Array(records.dropFirst(5))) + Array(server.flight().joined())
        return stride(from: 0, to: messages.count, by: size).flatMap {
            TestRecords.plain(.handshake, Array(messages[$0..<min($0 + size, messages.count)]))
        }
    }

    /// Takes the client's flight at the start of `bytes`, and gives this side's ChangeCipherSpec and Finished.
    mutating func finish(_ bytes: inout [UInt8]) throws -> [UInt8] {
        #expect(bytes.starts(with: [22, 3, 3]))
        let size = 5 + Int(bytes[3]) << 8 + Int(bytes[4])
        try server.takeKeyExchange(Array(bytes[5..<size]))
        bytes.removeFirst(size)
        #expect(bytes.starts(with: TestRecords.plain(.changeCipherSpec, [1])))
        bytes.removeFirst(6)
        (reading, writing) = (TLS12TestRecords(server.keys!.client), TLS12TestRecords(server.keys!.server))
        let (type, finished) = try reading!.open(&bytes)
        let isAccepted = server.accepts(finished)
        #expect(type == .handshake && isAccepted)
        return TestRecords.plain(.changeCipherSpec, [1]) + writing!.seal(server.finished(), .handshake)
    }
}

private extension TLS12TestRecords {
    /// Checks and removes the first record of `bytes`.
    mutating func expect(_ type: TLSContentType, _ content: [UInt8], in bytes: inout [UInt8]) throws {
        let record = try open(&bytes)
        #expect(record.type == type && record.content == content)
    }
}

private func makeConnection(recordLimit: UInt64? = nil) -> TLSClientConnection {
    TLSClientConnection(makeClient(), recordLimit: recordLimit)
}

/// A connection made with `peer`.
private func connect(_ peer: inout Peer, recordLimit: UInt64? = nil) throws -> TLSClientConnection {
    var client = makeConnection(recordLimit: recordLimit)
    _ = try client.take(peer.answer(client.written()))
    var flight = try client.written([1, 2, 3]) // Not sent yet: the server's Finished hasn't come.
    let last = try peer.finish(&flight)
    #expect(flight.isEmpty && client.status == .handshaking)
    #expect(try client.take(last).isEmpty)
    #expect(client.status == .connected && client.version == .tls1_2)
    return client
}

@Suite struct TLS12ClientConnectionTests {
    @Test(arguments: TLS12CipherSuite.allCases) func dataBothWays(suite: TLS12CipherSuite) throws {
        var options = suite.isECDSA ? TLS12TestServer.Options() : TLS12ClientHandshakeTests.rsa
        options.suite = suite
        var peer = Peer(options)
        var client = try connect(&peer)
        for (room, counts) in [(40_000, [0, 1, 100, 16_384, 16_385, 100_000]), (1_500, [3_000]), (1_000, [2_500]), (7, [40]), (1, [1, 40])] {
            for count in counts {
                let data = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) }
                var bytes = try client.written(data, room: room), opened: [UInt8] = []
                #expect(client.hasPendingOutput == false)
                while !bytes.isEmpty {
                    let (type, content) = try peer.reading!.open(&bytes)
                    #expect(type == .applicationData)
                    opened += content
                }
                #expect(opened == data, "\(count) bytes, room for \(room)")
                var records: [UInt8] = peer.writing!.seal([]) // An empty record is allowed (RFC 5246, 6.2.1).
                for start in stride(from: 0, to: count, by: 9_999) {
                    records += peer.writing!.seal(Array(data[start..<min(start + 9_999, count)]))
                }
                #expect(try client.take(records, by: 12_345) == data)
            }
        }
    }

    /// The handshake with little room: everything pending goes, in pieces.
    @Test(arguments: [100, 7, 1]) func littleRoom(room: Int) throws {
        var client = makeConnection(), peer = Peer()
        _ = try client.take(peer.answer(client.written(room: room)))
        var flight = try client.written(room: room)
        _ = try client.take(peer.finish(&flight))
        #expect(flight.isEmpty && client.status == .connected)
    }

    @Test(arguments: [1 << 14, 1, 50, 300]) func recordsCut(perRecord: Int) throws { try Self.recordsCut(perRecord: perRecord, shard: 0) }
    @Test func truncated() throws { try Self.truncated(shard: 0) }
    @Test func recordBytesChanged() throws { try Self.recordBytesChanged(shard: 0) }

    /// What a server sends in a whole connection, for the client of the fixed seed: its first flight, and the rest.
    struct Recording {
        var bytes: [UInt8]
        let first: Int

        init(perRecord: Int = 1 << 14) throws {
            var client = makeConnection(), peer = Peer()
            bytes = try peer.answer(client.written(), perRecord: perRecord)
            first = bytes.count
            _ = try client.take(bytes)
            var flight = try client.written()
            bytes += try peer.finish(&flight) + peer.writing!.seal([UInt8]("hello".utf8))
        }
    }

    /// The server's bytes split in two at every place, and a byte at a time.
    static func recordsCut(perRecord: Int, shard: Int) throws {
        let recording = try Recording(perRecord: perRecord), bytes = recording.bytes
        for cut in stride(from: shard, through: bytes.count, by: perRecord == 1 ? 101 * TLSClientHandshakeTests.shards : TLSClientHandshakeTests.shards) {
            var client = makeConnection()
            var waiting: [UInt8] = [], data: [UInt8] = []
            for piece in [bytes[..<cut], bytes[cut...]] {
                waiting += piece
                data += try client.received(&waiting)
                if client.status == .certificateDecision {
                    try client.acceptCertificate()
                    data += try client.received(&waiting)
                }
            }
            #expect(data == Array("hello".utf8) && waiting.isEmpty, "cut at \(cut)")
        }
        var trickled = makeConnection()
        #expect(try trickled.take(bytes, by: 1) == Array("hello".utf8))
    }

    /// A server may hang up while its certificate is looked at: accepting it then finds the connection over, and refusing it does nothing.
    @Test(arguments: [true, false]) func theCertificateIsJudgedTooLate(_ hangsUp: Bool) throws {
        let recording = try Recording()
        var client = makeConnection(), waiting = Array(recording.bytes[..<recording.first])
        _ = try client.received(&waiting)
        #expect(client.status == .certificateDecision)
        let error: TLSClientError
        if hangsUp {
            #expect(throws: TLSClientError.truncated) { try client.receiveEnd() }
            error = .truncated
        } else {
            client.close()
            error = .failed(.userCanceled)
        }
        #expect(throws: error) { try client.acceptCertificate() }
        client.rejectCertificate(.unknownCA)
        #expect(throws: error) { try client.receiveEnd() }
        #expect(client.status == .failed)
    }

    static func truncated(shard: Int) throws {
        let bytes = try Recording().bytes
        for count in stride(from: bytes.count - shard, through: 0, by: -TLSClientHandshakeTests.shards) {
            var client = makeConnection()
            let data = try client.take(Array(bytes[..<count]))
            #expect(data == (count == bytes.count ? Array("hello".utf8) : []))
            #expect(throws: TLSClientError.truncated) { try client.receiveEnd() }
            #expect(client.status == .failed)
        }
    }

    /// Every byte of the server's records changed: an error, and an alert for it, never data.
    static func recordBytesChanged(shard: Int) throws {
        let bytes = try Recording().bytes
        for index in stride(from: shard, to: bytes.count, by: TLSClientHandshakeTests.shards) {
            var client = makeConnection()
            _ = try client.written()
            var changed = bytes
            changed[index] ^= 0x41
            do throws(TLSClientError) {
                let data = try client.take(changed)
                // The first record's version, before the server has chosen one, is ignored (as in TLS 1.3).
                let isVersion = index == 1 || index == 2
                #expect(isVersion ? data == Array("hello".utf8) : data.isEmpty, "byte \(index)")
                if !isVersion { #expect(throws: TLSClientError.truncated) { try client.receiveEnd() } }
            } catch {
                #expect(client.status == .failed)
                #expect(error.alertToSend == nil || client.hasPendingOutput, "byte \(index): \(error)")
            }
        }
    }

    // MARK: ChangeCipherSpec

    /// CVE-2014-0224 and its kin: a ChangeCipherSpec before the server chose, after each of its messages, twice, malformed,
    /// or left out.
    @Test func changeCipherSpec() throws {
        let good = TestRecords.plain(.changeCipherSpec, [1])
        /// The first flight in a record a message, `records` after the first `count` of them.
        func inserting(_ records: [UInt8], after count: Int) throws -> TLSClientError? {
            var options = TLS12TestServer.Options()
            options.requestsCertificate = true
            var client = makeConnection(), server = TLS12TestServer(options)
            let messages = try [server.serverHello(for: Array(client.written().dropFirst(5)))] + server.flight()
            var bytes = messages.map { TestRecords.plain(.handshake, $0) }
            bytes.insert(records, at: count)
            do throws(TLSClientError) {
                _ = try client.take(Array(bytes.joined()))
                return nil
            } catch {
                return error
            }
        }
        for count in 0...4 {
            #expect(try inserting(good, after: count) == .failed(.unexpectedMessage), "after \(count)")
        }
        // While the certificate is judged, it's left where it is; then this side's flight has been made, and it's only early by
        // what the server can't have read: its Finished, under the right keys, is still what counts.
        #expect(try inserting([], after: 0) == nil)
        for (bytes, alert) in [
            (TestRecords.plain(.changeCipherSpec, [2]), .illegalParameter), (TestRecords.plain(.changeCipherSpec, [1, 1]), .illegalParameter),
            (TestRecords.plain(.changeCipherSpec, []), .illegalParameter), (good + good, .unexpectedMessage),
            ([23, 3, 3, 0, 40], .unexpectedMessage), // Data before Finished.
            (TestRecords.plain(.handshake, [20, 0, 0, 12] + [UInt8](repeating: 0, count: 12)), .unexpectedMessage), // Finished, unprotected.
            (TestRecords.plain(.handshake, [20]) + good, .unexpectedMessage),
            (good + TestRecords.plain(.handshake, [20, 0, 0, 12] + [UInt8](repeating: 0, count: 12)), .badRecordMAC),
            (good + [23, 3, 3, 0, 40], .unexpectedMessage),
        ] as [([UInt8], TLSAlert)] {
            var client = makeConnection(), peer = Peer()
            _ = try client.take(peer.answer(client.written()))
            var flight = try client.written()
            _ = try peer.finish(&flight)
            #expect(throws: TLSClientError.failed(alert), "\(bytes)") { _ = try client.take(bytes) }
            // The alert under this side's keys, which have been in use since its Finished.
            var written = try client.written([9])
            try peer.reading!.expect(.alert, [2, alert.rawValue], in: &written)
            #expect(written.isEmpty)
        }
    }

    // MARK: Records

    @Test func malformedRecords() throws {
        for (bytes, error) in [
            ([22, 3, 1, 0, 4], .failed(.protocolVersion)), ([22, 3, 3, 0x40, 1], .failed(.recordOverflow)), ([22, 3, 3, 0, 0], .failed(.unexpectedMessage)),
            ([23, 3, 3, 0, 1], .failed(.unexpectedMessage)), ([24], .failed(.unexpectedMessage)), ([21, 3, 3, 0, 1, 2], .failed(.decodeError)),
            ([21, 3, 3, 0, 2, 2, 40], .peerAlert(.handshakeFailure)), ([21, 3, 3, 0, 2, 1, 0], .peerAlert(.closeNotify)),
            ([21, 3, 3, 0, 2, 3, 40], .failed(.illegalParameter)), (TestRecords.plain(.handshake, [11]) + [21, 3, 3, 0, 2, 1, 112], .failed(.unexpectedMessage)),
            (Array(repeating: [21, 3, 3, 0, 2, 1, 112], count: 9).flatMap(\.self), .failed(.unexpectedMessage)),
        ] as [([UInt8], TLSClientError)] {
            var client = makeConnection(), server = TLS12TestServer()
            _ = try client.take(TestRecords.plain(.handshake, server.serverHello(for: Array(client.written().dropFirst(5)))))
            #expect(throws: error, "\(bytes)") { _ = try client.take(bytes) }
            #expect(try client.written() == (error.alertToSend.map { [21, 3, 3, 0, 2, 2, $0.rawValue] } ?? []))
        }
    }

    /// A server that doesn't know the name warns and goes on: before ServerHello, and after it.
    @Test func warnings() throws {
        let warning = TestRecords.plain(.alert, [1, 112])
        var client = makeConnection(), server = TLS12TestServer()
        let hello = try server.serverHello(for: Array(client.written().dropFirst(5)))
        _ = try client.take(warning + TestRecords.plain(.handshake, hello) + warning + TestRecords.plain(.handshake, Array(server.flight().joined())))
        #expect(client.status == .handshaking && client.version == .tls1_2)
        // Fatal, it's the end; and with TLS 1.3 only, whichever.
        var other = makeConnection()
        #expect(throws: TLSClientError.peerAlert(.unrecognizedName)) { _ = try other.take(TestRecords.plain(.alert, [2, 112])) }
        var newer = TLSClientConnection(offering(.tls1_3))
        #expect(throws: TLSClientError.peerAlert(.unrecognizedName)) { _ = try newer.take(warning) }
    }

    // MARK: After the handshake

    /// Renegotiation is declined with a warning, once however often it's asked for, and data goes on.
    @Test func helloRequest() throws {
        var peer = Peer()
        var client = try connect(&peer)
        for _ in 0..<3 {
            let request = peer.writing!.seal([0, 0, 0, 0], .handshake) + peer.writing!.seal([0, 0, 0, 0], .handshake)
            #expect(try client.take(request + peer.writing!.seal([5]), by: 33) == [5])
            var written = try client.written([6])
            try peer.reading!.expect(.alert, [1, 100], in: &written)
            try peer.reading!.expect(.applicationData, [6], in: &written)
            #expect(written.isEmpty)
        }
        // A renegotiation nobody agreed to.
        let hello = peer.writing!.seal([2, 0, 0, 0], .handshake)
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try client.take(hello) }
        var late = Peer()
        var other = try connect(&late)
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try other.take(TestRecords.plain(.changeCipherSpec, [1])) }
    }

    @Test func closing() throws {
        var peer = Peer()
        var client = try connect(&peer)
        var waiting = peer.writing!.seal([1, 2]) + peer.writing!.seal([1, 0], .alert) + peer.writing!.seal([3])
        #expect(try client.received(&waiting) == [1, 2])
        #expect(client.status == .peerClosed)
        try client.receiveEnd()
        client.close()
        client.close()
        var bytes = try client.written([8])
        try peer.reading!.expect(.alert, [1, 0], in: &bytes)
        #expect(bytes.isEmpty)
        // This side first: the peer's data still comes.
        var other = Peer()
        var closing = try connect(&other)
        closing.close()
        #expect(try closing.take(other.writing!.seal([9])) == [9])
        #expect(throws: TLSClientError.truncated) { try closing.receiveEnd() }
        // Before the server's Finished: the end.
        var early = makeConnection(), server = Peer()
        _ = try early.take(server.answer(early.written()))
        early.close()
        #expect(early.status == .failed)
    }

    @Test func alertsAfterTheHandshake() throws {
        var peer = Peer()
        var client = try connect(&peer)
        let alert = peer.writing!.seal([2, TLSAlert.internalError.rawValue], .alert)
        #expect(throws: TLSClientError.peerAlert(.internalError)) { _ = try client.take(alert) }
        #expect(try client.written([1]).isEmpty)
        var sender = Peer()
        var other = try connect(&sender)
        var forged = sender.writing!.seal([1])
        forged[14] ^= 1
        #expect(throws: TLSClientError.failed(.badRecordMAC)) { _ = try other.take(forged) }
        var written = try other.written([1])
        try sender.reading!.expect(.alert, [2, 20], in: &written)
        #expect(written.isEmpty)
    }

    @Test func refusedCertificate() throws {
        var client = makeConnection(), peer = Peer()
        _ = try client.written()
        var second = makeConnection(), bytes = try peer.answer(second.written())
        _ = try client.received(&bytes)
        #expect(client.status == .certificateDecision && bytes.isEmpty)
        client.rejectCertificate(.certificateExpired)
        #expect(try client.written([1]) == [21, 3, 3, 0, 2, 2, 45])
    }

    /// TLS 1.2 has no key updates: at the key's limit, writing ends.
    @Test func recordLimit() throws {
        var peer = Peer()
        var client = try connect(&peer, recordLimit: 3) // Finished was the first.
        _ = try client.written([1])
        _ = try client.written([2])
        #expect(throws: TLSClientError.failed(.internalError)) { _ = try client.written([3]) }
        #expect(client.status == .failed)
    }

    /// An end is told apart from a cut even there: close_notify goes out past the limit.
    @Test func closeAtTheRecordLimit() throws {
        var peer = Peer()
        var client = try connect(&peer, recordLimit: 3)
        for byte in 1...2 as ClosedRange<UInt8> {
            var bytes = try client.written([byte])
            try peer.reading!.expect(.applicationData, [byte], in: &bytes)
        }
        client.close()
        var bytes = try client.written([])
        try peer.reading!.expect(.alert, [1, 0], in: &bytes)
        #expect(bytes.isEmpty)
    }

    /// A warning this client has no name for is a warning; what's fatal and unknown isn't passed over.
    @Test func unknownAlerts() throws {
        var peer = Peer()
        var client = try connect(&peer)
        #expect(try client.take(peer.writing!.seal([1, 41], .alert) + peer.writing!.seal([9])) == [9])
        #expect(throws: TLSClientError.failed(.illegalParameter)) { _ = try client.take(peer.writing!.seal([2, 41], .alert)) }
    }
}

/// The rest of the sweeps.
@Suite(.bulk) struct TLS12ClientBulkTests {
    @Test(arguments: [false, true], 1..<TLSClientHandshakeTests.shards)
    func bytesChanged(isRSA: Bool, shard: Int) throws { try TLS12ClientHandshakeTests.everyByteChanged(isRSA: isRSA, shard: shard) }

    @Test(arguments: 1..<TLSClientHandshakeTests.shards) func lengths(shard: Int) throws { try TLS12ClientHandshakeTests.everyLength(shard: shard) }

    @Test(arguments: [1 << 14, 1, 50, 300], 1..<TLSClientHandshakeTests.shards)
    func recordsCut(perRecord: Int, shard: Int) throws { try TLS12ClientConnectionTests.recordsCut(perRecord: perRecord, shard: shard) }

    @Test(arguments: 1..<TLSClientHandshakeTests.shards) func truncated(shard: Int) throws { try TLS12ClientConnectionTests.truncated(shard: shard) }

    @Test(arguments: 1..<TLSClientHandshakeTests.shards) func recordBytesChanged(shard: Int) throws {
        try TLS12ClientConnectionTests.recordBytesChanged(shard: shard)
    }
}

private extension TLSSignatureScheme {
    /// The certificate says that the key is for PSS only.
    var isForPSSKey: Bool { self == .rsaPSSKeySHA256 || self == .rsaPSSKeySHA384 || self == .rsaPSSKeySHA512 }
}
