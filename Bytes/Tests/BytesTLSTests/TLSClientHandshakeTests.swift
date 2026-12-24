import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// The handshake as messages: against the tests' server for every suite, group, and signature; then every message changed,
// cut, dropped, repeated, and reordered, and each rule of RFC 8446 (and 7301, 9001) broken with its alert expected.

private func configuration(quic: Bool = false) -> TLSClientConfiguration {
    TLSClientConfiguration(serverName: "example.com", applicationProtocols: [Array("h2".utf8), Array("http/1.1".utf8)],
                           quicTransportParameters: quic ? [0x01, 0x02, 0x40, 0x64] : nil)
}

/// A client whose random values come from a fixed seed.
private func makeClient(quic: Bool = false) -> TLSClientHandshake {
    var generator = SplitMix64(seed: 0x715_C11E)
    return TLSClientHandshake(configuration(quic: quic), using: &generator)
}

extension TLSClientHandshake {
    /// (Arrays: the span of a throwing call's result crashes the compiler, ~/Scratch/swift-bugs/28.)
    mutating func receive(_ bytes: [UInt8], at level: TLSEncryptionLevel) throws(TLSClientError) {
        try receive(bytes.span.bytes, at: level)
    }

    /// Expects this alert.
    mutating func receive(_ bytes: [UInt8], at level: TLSEncryptionLevel, expecting alert: TLSAlert) throws {
        #expect(throws: TLSClientError.failed(alert)) { try receive(bytes, at: level) }
    }

    mutating func feed(_ bytes: [UInt8], at level: TLSEncryptionLevel) throws(TLSClientError) {
        try receive(bytes, at: level)
        // The certificate is accepted wherever it's asked about.
        if status == .certificateDecision { try acceptCertificate() }
    }
}

/// Runs a client against `server` until ServerHello has been taken, a retry included if the server's options ask for one.
private func hello(_ client: inout TLSClientHandshake, _ server: inout TestServer) throws {
    var clientHello = client.takeOutput(at: .initial)
    if try server.options.cookie != nil || TestServer.Offer(clientHello).shares[server.options.group.rawValue] == nil {
        try client.receive(server.helloRetryRequest(for: clientHello), at: .initial)
        clientHello = client.takeOutput(at: .initial)
    }
    try client.receive(server.serverHello(for: clientHello), at: .initial)
}

/// The error a whole handshake with a server of these options ends in, or nil if it completes.
private func outcome(_ options: TestServer.Options, quic: Bool = false) throws -> TLSClientError? {
    var client = makeClient(quic: quic), server = TestServer(options)
    do {
        try hello(&client, &server)
        for message in server.flight() {
            try client.feed(message, at: .handshake)
        }
    } catch let error as TLSClientError {
        #expect(client.status == .failed)
        // A failure is final.
        #expect(throws: error) { try client.receive([1], at: .handshake) }
        return error
    }
    #expect(client.status == .complete)
    return nil
}

/// The options with ServerHello's body (after its header) changed by `edit`.
private func editing(
    _ type: TLSHandshakeType, _ options: TestServer.Options = .init(), _ edit: @escaping @Sendable (inout [UInt8]) -> Void
) -> TestServer.Options {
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

/// Adds an extension to a body that ends with its extension block, which starts at `offset`.
private func addExtension(_ body: inout [UInt8], at offset: Int, _ type: UInt16, _ contents: [UInt8]) {
    let block = Array(body[(offset + 2)...])
    body.removeSubrange(offset...)
    body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
        extensions += block
        extensions.appendExtension(type) { $0 += contents }
    }
}

/// Where ServerHello's extensions start: after the version, random, 32-byte session ID, suite, and compression.
private let serverHelloExtensions = 2 + 32 + 1 + 32 + 2 + 1

@Suite struct TLSClientHandshakeTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let suite: TLSCipherSuite, group: TLSNamedGroup, identity: ServerIdentity.Kind
        var testDescription: String { "\(suite) \(group) \(identity)" }

        static let all: [Case] = TLSCipherSuite.allCases.flatMap { suite in
            TLSNamedGroup.allCases.flatMap { group in ServerIdentity.Kind.allCases.map { Case(suite: suite, group: group, identity: $0) } }
        }
    }

    /// Every suite with every group (P-384 by a HelloRetryRequest) and every signature, certificates asked for and not.
    @Test(arguments: Case.all) func completes(_ test: Case) throws {
        for (requestsCertificate, cookie) in [(false, nil), (true, [1, 2, 3])] as [(Bool, [UInt8]?)] {
            var options = TestServer.Options()
            (options.suite, options.group, options.identity) = (test.suite, test.group, test.identity)
            (options.requestsCertificate, options.cookie) = (requestsCertificate, cookie)
            options.applicationProtocol = "http/1.1"
            var client = makeClient(), server = TestServer(options)
            try hello(&client, &server)
            #expect(client.cipherSuite == test.suite)
            #expect(client.secret(.handshake, .client)?.array == server.clientHandshake?.array)
            #expect(client.secret(.handshake, .server)?.array == server.serverHandshake?.array)
            #expect(client.secret(.application, .client) == nil)
            let flight = server.flight()
            for message in flight.dropLast() {
                try client.receive(message, at: .handshake)
            }
            #expect(client.status == .certificateDecision)
            #expect(client.certificateChain == [ServerIdentity.all[test.identity]!.certificate, [0x30, 0x00]])
            // Finished may come before the decision: it waits.
            try client.receive(flight.last!, at: .handshake)
            #expect(client.status == .certificateDecision)
            #expect(client.takeOutput(at: .handshake).isEmpty)
            try client.acceptCertificate()
            #expect(client.status == .complete)
            #expect(client.applicationProtocol == Array("http/1.1".utf8))
            #expect(client.secret(.application, .client)?.array == server.clientApplication?.array)
            #expect(client.secret(.application, .server)?.array == server.serverApplication?.array)
            #expect(server.accepts(client.takeOutput(at: .handshake)))
            // Tickets are taken and dropped; nothing else is expected now.
            try client.receive([4, 0, 0, 2, 9, 9, 4, 0], at: .application)
            try client.receive([0, 1, 7], at: .application)
            #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive([24, 0, 0, 1, 0], at: .application) }
        }
    }

    // MARK: ClientHello

    /// Offering TLS 1.3 only (`TLS12ClientHandshakeTests` has both versions').
    @Test func clientHello() throws {
        var newest = configuration()
        newest.minimumVersion = .tls1_3
        var client = TLSClientHandshake(newest)
        let offer = try TestServer.Offer(client.takeOutput(at: .initial))
        #expect(client.takeOutput(at: .initial).isEmpty)
        #expect(offer.sessionID.count == 32)
        #expect(offer.suites.count == 3)
        #expect(offer.extensions.map(\.type) == [0, 43, 10, 13, 51, 16])
        #expect(offer[TLSExtensionType.serverName] == [0, 14, 0, 0, 11] + Array("example.com".utf8))
        #expect(offer[TLSExtensionType.supportedVersions] == [2, 3, 4])
        #expect(offer[TLSExtensionType.supportedGroups] == [0, 10, 0x11, 0xEC, 0, 0x1D, 0, 0x17, 0, 0x18, 0, 0x19])
        #expect(offer[TLSExtensionType.applicationLayerProtocolNegotiation] == [0, 12, 2] + Array("h2".utf8) + [8] + Array("http/1.1".utf8))
        #expect(offer.shares[0x1D]?.count == 32)
        // The hybrid's: ML-KEM's key, then X25519's. P-256 and P-384 have to be asked for.
        #expect(offer.shares[0x11EC]?.count == 1184 + 32 && offer.shares[0x11EC]?.suffix(32) == offer.shares[0x1D]?[...])
        #expect(offer.shares.count == 2)
        // Two clients share nothing.
        var one = TLSClientHandshake(configuration()), two = TLSClientHandshake(configuration())
        let first = try TestServer.Offer(one.takeOutput(at: .initial)), second = try TestServer.Offer(two.takeOutput(at: .initial))
        #expect(first.random != second.random && first.sessionID != second.sessionID && first.shares[0x1D] != second.shares[0x1D])
        #expect(first.shares[0x11EC]?.prefix(1184) != second.shares[0x11EC]?.prefix(1184))
    }

    /// Without the hybrid, and with TLS 1.2 only, which hasn't got it: not listed, no share, and refused from a server that names it.
    @Test func withoutPostQuantumKeyExchange() throws {
        var classical = configuration(), oldest = configuration()
        classical.keyExchangeGroups.removeFirst()
        oldest.maximumVersion = .tls1_2
        for configuration in [classical, oldest] {
            var client = TLSClientHandshake(configuration)
            let offer = try TestServer.Offer(client.takeOutput(at: .initial))
            #expect(offer[TLSExtensionType.supportedGroups] == [0, 8, 0, 0x1D, 0, 0x17, 0, 0x18, 0, 0x19])
            #expect(offer.shares.keys.sorted() == (configuration.maximumVersion == .tls1_2 ? [] : [0x1D]))
        }
        var options = TestServer.Options()
        options.group = .x25519MLKEM768
        var client = TLSClientHandshake(classical), server = TestServer(options)
        try client.receive(server.helloRetryRequest(for: client.takeOutput(at: .initial)), at: .initial, expecting: .illegalParameter)
        client = TLSClientHandshake(classical)
        server = TestServer(editing(.serverHello) { $0.replaceSubrange((serverHelloExtensions + 12)..<(serverHelloExtensions + 14), with: [0x11, 0xEC]) })
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial, expecting: .illegalParameter)
        // The classical groups go on without it.
        client = TLSClientHandshake(classical)
        server = TestServer()
        try hello(&client, &server)
        for message in server.flight() {
            try client.feed(message, at: .handshake)
        }
        #expect(client.status == .complete)
    }

    /// The hybrid's share from the server, wrong in every part.
    @Test func hybridShares() throws {
        var options = TestServer.Options()
        options.group = .x25519MLKEM768
        /// ServerHello with its key_share changed; the entry's length follows.
        func share(_ edit: @escaping @Sendable (inout [UInt8]) -> Void) -> TestServer.Options {
            editing(.serverHello, options) { body in
                var share = Array(body[(serverHelloExtensions + 16)...])
                edit(&share)
                body.removeSubrange(serverHelloExtensions...)
                body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                    extensions.appendExtension(TLSExtensionType.supportedVersions) { $0.append(bigEndian: 0x0304) }
                    extensions.appendExtension(TLSExtensionType.keyShare) { contents in
                        contents.append(bigEndian: 0x11EC)
                        contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += share }
                    }
                }
            }
        }
        #expect(try outcome(share { $0 = Array($0.prefix(1120)) }) == nil)
        // Lengths: refused before anything is decapsulated.
        for count in [0, 32, 1088, 1119] {
            #expect(try outcome(share { $0 = Array($0.prefix(count)) }) == .failed(.illegalParameter), "\(count) bytes")
        }
        #expect(try outcome(share { $0.append(0) }) == .failed(.illegalParameter))
        // X25519's all-zero secret is refused in the hybrid too.
        #expect(try outcome(share { $0.replaceSubrange(1088..., with: [UInt8](repeating: 0, count: 32)) }) == .failed(.illegalParameter))
        // A ciphertext that isn't the server's gives another secret, which only its Finished shows; so does another X25519 key.
        for offset in [0, 959, 960, 1087, 1088] {
            #expect(try outcome(share { $0[offset] ^= 1 }) == .failed(.decryptError), "byte \(offset)")
        }
        // The parts the other way round.
        #expect(try outcome(share { $0 = Array($0[1088...] + $0[..<1088]) }) == .failed(.decryptError))
    }

    @Test(arguments: [
        ("example.com", "example.com"), ("example.com.", "example.com"), ("a_b.xn--bcher-kva.example", "a_b.xn--bcher-kva.example"),
        ("localhost", "localhost"), ("127.0.0.1", nil), ("127.1", nil), ("1.2.3.0x4", nil), ("::1", nil), ("[::1]", nil), ("", nil), (".", nil),
        ("a..", nil), ("bücher.example", nil), ("a b", nil), ("3com.example", "3com.example"), ("1.2.3.4.com", "1.2.3.4.com"),
    ] as [(String, String?)])
    func serverNames(name: String, sent: String?) {
        #expect(TLSClientConfiguration(serverName: name).serverNameIndication == sent.map { Array($0.utf8) })
    }

    /// The largest cookie taken goes back whole; a larger one is refused, before it's too much for the message it would go back in.
    @Test(arguments: [(TLSClientHandshake.maximumCookieByteCount, true), (TLSClientHandshake.maximumCookieByteCount + 1, false), (65000, false)])
    func largeCookies(_ byteCount: Int, _ isTaken: Bool) throws {
        var options = TestServer.Options()
        options.cookie = [UInt8](repeating: 7, count: byteCount)
        var client = makeClient(), server = TestServer(options)
        let retry = try server.helloRetryRequest(for: client.takeOutput(at: .initial))
        guard isTaken else {
            #expect(throws: (any Error).self) { try client.receive(retry, at: .initial) }
            return
        }
        try client.receive(retry, at: .initial)
        #expect(try TestServer.Offer(client.takeOutput(at: .initial))[TLSExtensionType.cookie]?.count == byteCount + 2)
    }

    /// The second ClientHello is the first with the share asked for alone, and the cookie (RFC 8446, 4.1.2).
    @Test func secondClientHello() throws {
        var options = TestServer.Options()
        (options.group, options.cookie) = (.secp384r1, [7, 8, 9])
        var client = makeClient(), server = TestServer(options)
        let message = client.takeOutput(at: .initial)
        try client.receive(server.helloRetryRequest(for: message), at: .initial)
        let first = try TestServer.Offer(message), second = try TestServer.Offer(client.takeOutput(at: .initial))
        #expect(second.random == first.random && second.sessionID == first.sessionID && second.suites == first.suites)
        #expect(second.shares.keys.sorted() == [0x18])
        #expect(second[TLSExtensionType.cookie] == [0, 3, 7, 8, 9])
        for type in first.extensions.map(\.type) where type != TLSExtensionType.keyShare {
            #expect(first[type] == second[type], "extension \(type)")
        }
        // With a cookie only, the shares stay as they were.
        options.group = .x25519
        var other = makeClient(), cookieServer = TestServer(options)
        let hello = other.takeOutput(at: .initial)
        try other.receive(cookieServer.helloRetryRequest(for: hello), at: .initial)
        #expect(try TestServer.Offer(other.takeOutput(at: .initial)).shares == TestServer.Offer(hello).shares)
    }

    // MARK: Rules

    struct Rule: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let options: TestServer.Options
        let error: TLSClientError?

        init(_ description: String, _ options: TestServer.Options, _ alert: TLSAlert?) {
            (testDescription, self.options, error) = (description, options, alert.map { .failed($0) })
        }

        init(_ description: String, _ options: TestServer.Options, error: TLSClientError) {
            (testDescription, self.options, self.error) = (description, options, error)
        }
    }

    static let retry: TestServer.Options = {
        var options = TestServer.Options()
        options.group = .secp384r1
        return options
    }()

    /// ServerHello's and HelloRetryRequest's rules (RFC 8446, 4.1.3, 4.1.4, 4.2).
    static let serverHelloRules: [Rule] = {
        /// Without supported_versions: TLS 1.2's.
        @Sendable func removeExtensions(_ body: inout [UInt8]) { body.removeSubrange(serverHelloExtensions...) }
        func change(_ index: Int, _ value: UInt8, _ options: TestServer.Options = .init()) -> TestServer.Options {
            editing(.serverHello, options) { $0[index] = value }
        }
        return [
            Rule("as it should be", .init(), nil),
            Rule("TLS 1.2 with a suite of TLS 1.3", editing(.serverHello) { removeExtensions(&$0) }, .illegalParameter),
            Rule("TLS 1.1", editing(.serverHello) { body in
                removeExtensions(&body)
                body[1] = 2
            }, error: .unsupportedServerVersion),
            Rule("downgraded to TLS 1.2", editing(.serverHello) { body in
                removeExtensions(&body)
                body.replaceSubrange(26..<34, with: hex("444f574e47524401"))
            }, .illegalParameter),
            Rule("downgraded to TLS 1.1", editing(.serverHello) { body in
                removeExtensions(&body)
                body.replaceSubrange(26..<34, with: hex("444f574e47524400"))
            }, .illegalParameter),
            Rule("legacy_version", change(1, 4), .illegalParameter),
            Rule("session ID", change(40, 0), .illegalParameter),
            Rule("session ID left out", editing(.serverHello) { $0.replaceSubrange(34..<67, with: [0]) }, .illegalParameter),
            Rule("session ID too long", editing(.serverHello) { $0.replaceSubrange(34..<67, with: [33] + [UInt8](repeating: 1, count: 33)) }, .decodeError),
            Rule("a suite not offered", change(68, 4), .illegalParameter),
            Rule("a TLS 1.2 suite", change(67, 0xC0), .illegalParameter),
            Rule("compression", change(69, 1), .illegalParameter),
            Rule("selected_version", change(77, 3), .illegalParameter),
            Rule("a group without a share", change(serverHelloExtensions + 2 + 6 + 5, 0x18), .illegalParameter),
            Rule("an unknown group", change(serverHelloExtensions + 2 + 6 + 5, 0x1E), .illegalParameter),
            Rule("no key_share", editing(.serverHello) { body in
                removeExtensions(&body)
                body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0.appendExtension(43) { $0.append(bigEndian: 0x0304) } }
            }, .missingExtension),
            Rule("an all-zero X25519 secret", editing(.serverHello) { $0.replaceSubrange(($0.count - 32)..., with: [UInt8](repeating: 0, count: 32)) }, .illegalParameter),
            Rule("an extension not offered", editing(.serverHello) { addExtension(&$0, at: serverHelloExtensions, TLSExtensionType.preSharedKey, [0, 0]) }, .unsupportedExtension),
            Rule("an extension of another message", editing(.serverHello) { addExtension(&$0, at: serverHelloExtensions, 16, []) }, .illegalParameter),
            Rule("a cookie", editing(.serverHello) { addExtension(&$0, at: serverHelloExtensions, TLSExtensionType.cookie, [0, 1, 1]) }, .unsupportedExtension),
            Rule("an extension twice", editing(.serverHello) { addExtension(&$0, at: serverHelloExtensions, 43, [3, 4]) }, .illegalParameter),
            Rule("bytes after the extensions", editing(.serverHello) { $0.append(0) }, .decodeError),
            Rule("HelloRetryRequest for a share already sent", editing(.serverHello, retry) { $0[$0.count - 1] = 0x1D }, .illegalParameter),
            Rule("HelloRetryRequest for the hybrid's share, already sent", editing(.serverHello, retry) { $0.replaceSubrange(($0.count - 2)..., with: [0x11, 0xEC]) }, .illegalParameter),
            Rule("HelloRetryRequest for a group not offered", editing(.serverHello, retry) { $0[$0.count - 1] = 0x1E }, .illegalParameter),
            Rule("HelloRetryRequest that changes nothing", editing(.serverHello, retry) { body in
                removeExtensions(&body)
                body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0.appendExtension(43) { $0.append(bigEndian: 0x0304) } }
            }, .illegalParameter),
            Rule("HelloRetryRequest with an empty cookie", editing(.serverHello, retry) { addExtension(&$0, at: serverHelloExtensions, 44, [0, 0]) }, .decodeError),
        ]
    }()

    @Test(arguments: serverHelloRules) func serverHello(_ rule: Rule) throws { #expect(try outcome(rule.options) == rule.error) }

    /// After a HelloRetryRequest: no second one, the same suite, and the group asked for.
    @Test func afterHelloRetryRequest() throws {
        for edit in 0..<5 {
            var client = makeClient(), server = TestServer(Self.retry)
            let first = client.takeOutput(at: .initial)
            let retry = try server.helloRetryRequest(for: first)
            try client.receive(retry, at: .initial)
            let second = client.takeOutput(at: .initial)
            var message = try server.serverHello(for: second)
            switch edit {
            case 0:
                #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive(retry, at: .initial) }
            case 1:
                message[4 + 68] = 3
                #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(message, at: .initial) }
            default:
                // Groups whose shares the second ClientHello no longer has, or never had.
                message.replaceSubrange((4 + serverHelloExtensions + 2 + 6 + 4)..<(4 + serverHelloExtensions + 2 + 6 + 6), with: [[0, 0x17], [0, 0x1D], [0x11, 0xEC]][edit - 2])
                #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(message, at: .initial) }
            }
        }
    }

    /// The rest of the flight's rules.
    static let flightRules: [Rule] = {
        func extensions(_ type: UInt16, _ contents: [UInt8]) -> TestServer.Options {
            editing(.encryptedExtensions) { addExtension(&$0, at: 0, type, contents) }
        }
        func certificate(_ edit: @escaping @Sendable (inout [UInt8]) -> Void) -> TestServer.Options { editing(.certificate, .init(), edit) }
        func request(_ edit: @escaping @Sendable (inout [UInt8]) -> Void) -> TestServer.Options {
            var options = TestServer.Options()
            options.requestsCertificate = true
            return editing(.certificateRequest, options, edit)
        }
        @Sendable func list(_ body: inout [UInt8], _ entries: (inout [UInt8]) -> Void) {
            body = [0]
            body.append(sectionPrefixedBy: Byte3.self, .bigEndian, entries)
        }
        var p384 = TestServer.Options()
        p384.identity = .p384
        return [
            Rule("server_name acknowledged", extensions(0, []), nil),
            Rule("supported_groups", extensions(10, [0, 2, 0, 0x1D]), nil),
            Rule("server_name with contents", extensions(0, [1]), .decodeError),
            Rule("early_data", extensions(42, []), .unsupportedExtension),
            Rule("record_size_limit", extensions(28, [0x40, 0]), .unsupportedExtension),
            Rule("QUIC's parameters over TCP", extensions(57, []), .unsupportedExtension),
            Rule("key_share", extensions(51, []), .illegalParameter),
            Rule("ALPN not offered", extensions(16, [0, 3, 2, 0x68, 0x33]), .illegalParameter),
            Rule("ALPN twice in one", extensions(16, [0, 6, 2, 0x68, 0x32, 2, 0x68, 0x32]), .decodeError),
            Rule("ALPN empty", extensions(16, [0, 0]), .decodeError),
            Rule("ALPN with an empty name", extensions(16, [0, 1, 0]), .illegalParameter),
            Rule("bytes after EncryptedExtensions", editing(.encryptedExtensions) { $0.append(0) }, .decodeError),
            Rule("CertificateRequest with a context", request { $0.replaceSubrange(0..<1, with: [1, 9]) }, .illegalParameter),
            Rule("CertificateRequest without algorithms", request { $0 = [0, 0, 0] }, .missingExtension),
            Rule("Certificate with a context", certificate { $0.replaceSubrange(0..<1, with: [1, 9]) }, .illegalParameter),
            Rule("no certificates", certificate { list(&$0) { _ in } }, .decodeError),
            Rule("an empty certificate", certificate { list(&$0) { $0 += [0, 0, 0, 0, 0] } }, .decodeError),
            Rule("33 certificates", certificate { list(&$0) { entries in
                for _ in 0..<33 {
                    entries += [0, 0, 1, 0, 0, 0]
                }
            } }, .badCertificate),
            Rule("a certificate extension not asked for", certificate { list(&$0) { $0 += [0, 0, 1, 0, 0, 4, 0, 5, 0, 0] } }, .unsupportedExtension),
            Rule("not a certificate", certificate { list(&$0) { $0 += [0, 0, 2, 0x30, 0, 0, 0] } }, .badCertificate),
            Rule("a scheme for another curve", editing(.certificateVerify, p384) { $0[0] = 4 }, .illegalParameter),
            Rule("a scheme for another kind of key", editing(.certificateVerify) { $0.replaceSubrange(0..<2, with: [8, 4]) }, .illegalParameter),
            Rule("a scheme not offered", editing(.certificateVerify) { $0.replaceSubrange(0..<2, with: [8, 7]) }, .illegalParameter),
            Rule("a signature that isn't one", editing(.certificateVerify) { $0 = [4, 3, 0, 1, 0] }, .decryptError),
            Rule("a wrong signature", editing(.certificateVerify) { $0[$0.count - 1] ^= 1 }, .decryptError),
            Rule("a wrong Finished", editing(.finished) { $0[0] ^= 1 }, .decryptError),
            Rule("a short Finished", editing(.finished) { $0.removeLast() }, .decodeError),
            Rule("a long Finished", editing(.finished) { $0.append(0) }, .decodeError),
            Rule("an empty Finished", editing(.finished) { $0 = [] }, .decodeError),
        ]
    }()

    @Test(arguments: flightRules) func flight(_ rule: Rule) throws { #expect(try outcome(rule.options) == rule.error) }

    /// PKCS #1 v1.5 is refused though it's offered (for certificates), its signature being right; and SHA-1's schemes.
    @Test func forbiddenSchemes() throws {
        for scheme: UInt16 in [0x0401, 0x0201, 0x0203] {
            var options = TestServer.Options()
            options.identity = .rsaSHA256
            var client = makeClient(), server = TestServer(options)
            try hello(&client, &server)
            try client.receive(server.encryptedExtensions() + server.certificate(), at: .handshake)
            let message = server.certificateVerify(scheme: scheme, signature: ServerIdentity.forbiddenSignature(of: server.signedContent))
            #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(message, at: .handshake) }
        }
    }

    /// A key usage without digitalSignature forbids the signature TLS 1.3 needs.
    @Test(arguments: [([7, 0x80], nil), ([5, 0x20], .illegalParameter)] as [([UInt8], TLSAlert?)])
    func keyUsage(bits: [UInt8], alert: TLSAlert?) throws {
        let certificate = ServerIdentity(.p256, keyUsage: bits).certificate
        let options = editing(.certificate) { body in
            body = [0]
            body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                list.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += certificate }
                list += [0, 0]
            }
        }
        #expect(try outcome(options) == alert.map { .failed($0) })
    }

    @Test func refusedCertificate() throws {
        var client = makeClient(), server = TestServer()
        try hello(&client, &server)
        try client.receive(Array(server.flight().joined()), at: .handshake)
        #expect(client.status == .certificateDecision)
        client.rejectCertificate(.unknownCA)
        #expect(client.status == .failed)
        #expect(client.secret(.application, .client) == nil)
        #expect(client.takeOutput(at: .handshake).isEmpty)
        #expect(throws: TLSClientError.failed(.unknownCA)) { try client.receive([20], at: .handshake) }
    }

    /// While the certificate is being decided about, a Finished's worth of bytes waits; more isn't one.
    @Test func bytesDuringTheDecision() throws {
        var client = makeClient(), server = TestServer()
        try hello(&client, &server)
        let flight = server.flight()
        try client.receive(Array(flight.dropLast().joined()), at: .handshake)
        try client.receive(Array(flight.last!.prefix(20)), at: .handshake)
        try client.receive(Array(flight.last!.dropFirst(20)), at: .handshake)
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive([0], at: .handshake) }
    }

    // MARK: Order

    /// Every order of the flight's messages but the right one, and every one of them left out or sent twice.
    @Test func orders() throws {
        func permutations(_ items: [Int]) -> [[Int]] {
            guard items.count > 1 else { return [items] }
            return items.indices.flatMap { index in
                var rest = items
                let item = rest.remove(at: index)
                return permutations(rest).map { [item] + $0 }
            }
        }
        let right = [0, 1, 2, 3, 4]
        var orders = permutations(right).filter { $0 != right }
        for index in right where index != 1 { // CertificateRequest is optional: left out, only the hashes differ.
            orders.append(right.filter { $0 != index })
        }
        for index in right {
            orders.append(right.flatMap { $0 == index ? [$0, $0] : [$0] })
        }
        var options = TestServer.Options()
        options.requestsCertificate = true
        for order in orders {
            var client = makeClient(), server = TestServer(options)
            try hello(&client, &server)
            let flight = server.flight()
            var error: TLSClientError?
            do throws(TLSClientError) {
                for index in order {
                    try client.feed(flight[index], at: .handshake)
                }
            } catch let failure {
                error = failure
            }
            #expect(client.status != .complete, "\(order)")
            // Refused where it's out of place, but for two: CertificateRequest once CertificateVerify, which signs over
            // the messages before it, has shown it missing; and Finished never coming, which is waited for.
            let expected: TLSClientError? = order.starts(with: [0, 2, 3]) ? .failed(.decryptError) : order == [0, 1, 2, 3] ? nil : .failed(.unexpectedMessage)
            #expect(error == expected, "\(order)")
        }
        #expect(orders.count == 119 + 4 + 5)
    }

    /// In every state, every type of message that can't come then, and every level but its own.
    @Test func typesAndLevels() throws {
        // How many of ServerHello and the flight have been taken, with what may come next.
        let next: [[TLSHandshakeType]] = [
            [.serverHello], [.encryptedExtensions], [.certificateRequest, .certificate], [.certificate], [.certificateVerify], [], [.newSessionTicket],
        ]
        var options = TestServer.Options()
        options.requestsCertificate = true
        for (taken, expected) in next.enumerated() {
            let level: TLSEncryptionLevel = taken == 0 ? .initial : taken == 6 ? .application : .handshake
            func at(_ body: (inout TLSClientHandshake) throws -> Void) throws {
                var client = makeClient(), server = TestServer(options)
                if taken > 0 { try hello(&client, &server) }
                if taken > 1 {
                    for message in server.flight().prefix(taken == 6 ? 5 : taken - 1) {
                        try client.receive(message, at: .handshake)
                    }
                }
                if taken == 6 { try client.acceptCertificate() }
                try body(&client)
            }
            for type in TLSHandshakeType.allCases.map(\.rawValue) + [0, 3, 99, 255] where !expected.contains(where: { $0.rawValue == type }) {
                // One byte is enough to refuse it, except while deciding, when bytes wait.
                try at { client in
                    if taken == 5 {
                        try client.receive([type], at: level)
                        guard type != TLSHandshakeType.finished.rawValue else { return }
                        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.acceptCertificate() }
                    } else {
                        #expect(throws: TLSClientError.failed(.unexpectedMessage), "\(type) after \(taken)") { try client.receive([type], at: level) }
                    }
                }
            }
            for wrong in TLSEncryptionLevel.allCases where wrong != level {
                try at { client in
                    #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive([expected.first?.rawValue ?? 20], at: wrong) }
                }
            }
        }
    }

    /// RFC 8446, 5.1: nothing shares a record with the end of a flight's keys.
    @Test func bytesAcrossAKeyChange() throws {
        var client = makeClient(), server = TestServer()
        let first = client.takeOutput(at: .initial)
        let message = try server.serverHello(for: first)
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive(message + [8], at: .initial) }
        var retried = makeClient(), retryServer = TestServer(Self.retry)
        let retry = try retryServer.helloRetryRequest(for: retried.takeOutput(at: .initial))
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try retried.receive(retry + [2], at: .initial) }
        var finished = makeClient(), finishedServer = TestServer()
        try hello(&finished, &finishedServer)
        let flight = finishedServer.flight()
        try finished.receive(Array(flight.dropLast().joined()), at: .handshake)
        try finished.acceptCertificate()
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try finished.receive((flight.last! + [4]), at: .handshake) }
    }

    /// Lengths past what's taken are refused from the header, before anything is kept.
    @Test func hugeLengths() throws {
        var client = makeClient()
        #expect(throws: TLSClientError.failed(.decodeError)) { try client.receive([2, 0xFF, 0xFF, 0xFF], at: .initial) }
        var other = makeClient(), server = TestServer()
        try hello(&other, &server)
        try other.receive(server.encryptedExtensions(), at: .handshake)
        #expect(throws: TLSClientError.failed(.decodeError)) { try other.receive([11, 0x02, 0x00, 0x01], at: .handshake) }
    }

    // MARK: Changed and cut messages

    /// The server's messages, each with its level, and the client's flight so far replayed for each test: the client from
    /// its fixed seed answers the same every time.
    struct Recording {
        var messages: [(level: TLSEncryptionLevel, bytes: [UInt8])] = []

        init(_ options: TestServer.Options) throws {
            var client = makeClient(), server = TestServer(options)
            let hello = client.takeOutput(at: .initial)
            messages = try [(.initial, server.serverHello(for: hello))]
            messages += server.flight().map { (.handshake, $0) }
        }

        /// The client's end after `messages`: its error if it failed, or nil and whether it completed.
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

    /// The sweeps below run an eighth of their positions here, spread over the messages, and the others in
    /// `TLSClientBulkTests`.
    static let shards = 8

    @Test(arguments: [ServerIdentity.Kind.p256, .rsaSHA256]) func bytesChanged(identity: ServerIdentity.Kind) throws {
        try Self.everyByteChanged(identity: identity, shard: 0)
    }

    @Test func lengths() throws { try Self.everyLength(shard: 0) }

    /// Every byte of every message changed: never a trap, never a completed handshake.
    static func everyByteChanged(identity: ServerIdentity.Kind, shard: Int) throws {
        var options = TestServer.Options()
        (options.identity, options.requestsCertificate, options.applicationProtocol) = (identity, true, "h2")
        let recording = try Recording(options)
        #expect(recording.play().isComplete)
        var position = 0
        for index in recording.messages.indices {
            for offset in recording.messages[index].bytes.indices {
                position += 1
                guard position % shards == shard else { continue }
                // A bit at each end of the byte: small and large changes of lengths, types, and values.
                for change: UInt8 in [0x01, 0x80] {
                    var changed = recording
                    changed.messages[index].bytes[offset] ^= change
                    let end = changed.play()
                    #expect(!end.isComplete && (end.error != nil || end.isWaiting), "message \(index) byte \(offset) ^ \(change): \(end)")
                }
            }
        }
    }

    /// Every message cut at every length: its header saying so fails; bytes missing without a word leave it waiting, and
    /// what comes next fails.
    static func everyLength(shard: Int) throws {
        var options = TestServer.Options()
        options.requestsCertificate = true
        let recording = try Recording(options)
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

    /// The flight in pieces of every size gives the same handshake, a byte at a time included.
    @Test func inPieces() throws {
        for size in [1, 2, 3, 5, 7, 64, 255, 4_096] {
            var client = makeClient(), server = TestServer()
            try hello(&client, &server)
            let bytes = Array(server.flight().joined())
            for start in stride(from: 0, to: bytes.count, by: size) {
                try client.feed(Array(bytes[start..<min(start + size, bytes.count)]), at: .handshake)
            }
            #expect(client.status == .complete)
            #expect(server.accepts(client.takeOutput(at: .handshake)))
        }
    }

    // MARK: QUIC

    @Test func quic() throws {
        var options = TestServer.Options()
        (options.applicationProtocol, options.transportParameters) = ("h2", [4, 1, 0])
        var client = makeClient(quic: true), server = TestServer(options)
        let message = client.takeOutput(at: .initial)
        let offer = try TestServer.Offer(message)
        #expect(offer.sessionID.isEmpty)
        #expect(offer[TLSExtensionType.quicTransportParameters] == [0x01, 0x02, 0x40, 0x64])
        try client.receive(server.serverHello(for: message), at: .initial)
        for message in server.flight() {
            try client.feed(message, at: .handshake)
        }
        #expect(client.status == .complete)
        #expect(client.peerTransportParameters == [4, 1, 0])
        #expect(server.accepts(client.takeOutput(at: .handshake)))
        // RFC 9001, 6: KeyUpdate is an unexpected message.
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive([24, 0, 0, 1, 0], at: .application) }
        options.transportParameters = nil
        #expect(try outcome(options, quic: true) == .failed(.missingExtension))
        (options.applicationProtocol, options.transportParameters) = (nil, [])
        #expect(try outcome(options, quic: true) == .failed(.noApplicationProtocol))
    }
}

/// The rest of the sweeps: every byte changed and every length cut, in messages and in records.
@Suite(.bulk) struct TLSClientBulkTests {
    @Test(arguments: ServerIdentity.Kind.allCases, 1..<TLSClientHandshakeTests.shards)
    func bytesChanged(identity: ServerIdentity.Kind, shard: Int) throws {
        try TLSClientHandshakeTests.everyByteChanged(identity: identity, shard: shard)
    }

    @Test(arguments: 1..<TLSClientHandshakeTests.shards) func lengths(shard: Int) throws { try TLSClientHandshakeTests.everyLength(shard: shard) }

    @Test(arguments: [nil, 1, 50, 300] as [Int?], 1..<TLSClientHandshakeTests.shards)
    func recordsCut(perRecord: Int?, shard: Int) throws { try TLSClientConnectionTests.recordsCut(perRecord: perRecord, shard: shard) }

    @Test(arguments: 1..<TLSClientHandshakeTests.shards) func truncated(shard: Int) throws { try TLSClientConnectionTests.truncated(shard: shard) }

    @Test(arguments: 1..<TLSClientHandshakeTests.shards) func recordBytesChanged(shard: Int) throws {
        try TLSClientConnectionTests.recordBytesChanged(shard: shard)
    }
}

/// `signatureSchemes`: a server that signs with another than those offered breaks the protocol, in either version.
@Suite struct SignatureSchemesTests {
    @Test func offered() throws {
        var configuration = TLSClientConfiguration(serverName: "example.com")
        configuration.signatureSchemes = [.ed25519, .ecdsaP256SHA256]
        var client = TLSClientHandshake(configuration)
        #expect(try TestServer.Offer(client.takeOutput(at: .initial))[TLSExtensionType.signatureAlgorithms] == [0, 4, 8, 7, 4, 3])
    }

    @Test(arguments: [([.ecdsaP256SHA256], nil), ([.rsaPSSSHA256, .ecdsaP384SHA384], .illegalParameter)] as [([TLSSignatureScheme], TLSAlert?)])
    func verified(_ schemes: [TLSSignatureScheme], _ alert: TLSAlert?) throws {
        var configuration = TLSClientConfiguration(serverName: "example.com")
        configuration.signatureSchemes = schemes
        var client = TLSClientHandshake(configuration), server = TestServer(TestServer.Options())
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        var failure: TLSClientError?
        do throws(TLSClientError) {
            for message in server.flight() {
                try client.receive(message, at: .handshake)
                if client.status == .certificateDecision { try client.acceptCertificate() }
            }
        } catch { failure = error }
        #expect(failure == alert.map { .failed($0) })
    }
}
