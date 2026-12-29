import Bytes
import BytesCrypto
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Foundation

enum Operation: String, CaseIterable {
    case tls13, tls13AES256 = "tls13-aes256", tls13ChaCha = "tls13-chacha", tls13Unread = "tls13-refused", tls12, tls12Failed = "tls12-failed", ticket = "tls-ticket", quic, quicClosed = "quic-closed"
    case hmac, hkdf, pbkdf2, scrypt, blake2s, blake2sp
    case gcm, chacha, ctr, cbc, quicMask = "quic-mask"
    case p256Sign = "p256-sign", p256ECDH = "p256-ecdh", p384Sign = "p384-sign", p384ECDH = "p384-ecdh", p521Sign = "p521-sign", p521ECDH = "p521-ecdh"
    case x25519, ed25519, rsaSign = "rsa-sign", rsaDecrypt = "rsa-decrypt", rsaEncrypt = "rsa-encrypt"
    case hpke, hpkeSeal = "hpke-seal", mlkem
    case pem, pkcs12, tripleDES = "3des"
    case hash, keyCache = "key-cache", secretBytes = "secret-bytes"

    /// The secret's size, for one that takes any random bytes.
    var secretByteCount: Int {
        switch self {
        case .p384Sign, .p384ECDH: 48
        case .p521Sign, .p521ECDH: 66
        case .mlkem: 64
        case .tripleDES: 24
        default: 32
        }
    }
}

// MARK: - The other process: secrets, and the server's side

/// What an operation is given, and what's to be looked for afterwards.
struct Preparation {
    private var lines: [String] = []

    /// `isHeld`: a connection needs it while it lasts.
    private mutating func add(_ name: String, _ bytes: some Collection<UInt8>, isHeld: Bool = false) {
        var bytes = Array(bytes)
        while bytes.count % 8 != 0 {
            bytes.append(0)
        }
        lines.append("\(isHeld ? "held" : "secret")\t\(name)\t" + Self.hex(Self.masked(bytes)))
    }

    /// A value's own memory: a key schedule, a keyed hash's state.
    private mutating func add<Value: BitwiseCopyable>(_ name: String, of value: Value, isHeld: Bool = false) {
        withUnsafeBytes(of: value) { bytes in add(name, Array(bytes), isHeld: isHeld) }
    }

    private mutating func input(_ bytes: [UInt8]) { lines.append("input\t" + Self.hex(bytes)) }

    static func hex(_ bytes: [UInt8]) -> String {
        var text: [UInt8] = []
        text.append(asciiHexadecimalOf: bytes.span.bytes, uppercase: false)
        return String(decoding: text, as: UTF8.self)
    }

    static func masked(_ bytes: [UInt8]) -> [UInt8] {
        bytes.indices.map { bytes[$0] ^ UInt8(truncatingIfNeeded: Needles.mask >> (8 * ($0 % 8))) }
    }

    func write() {
        for line in lines {
            print(line)
        }
    }

    init(_ operation: Operation) throws {
        switch operation {
        case .tls13, .tls13Unread: try prepareTLS13(.aes128GCMSHA256)
        case .tls13AES256: try prepareTLS13(.aes256GCMSHA384)
        case .tls13ChaCha: try prepareTLS13(.chaCha20Poly1305SHA256)
        case .tls12: try prepareTLS12()
        case .tls12Failed: try prepareTLS12(isFinishedBad: true)
        case .ticket: try prepareTicket()
        case .quic, .quicClosed: prepareQUIC()
        case .rsaSign: prepareRSA()
        case .rsaDecrypt: prepareRSADecryption()
        case .pkcs12: preparePKCS12()
        default: preparePrimitive(operation)
        }
    }

    /// A traffic secret, and the keys and states made from it.
    private mutating func add(_ name: String, _ secret: TLSSecret, isHeld: Bool = false) {
        add(name, secret.bytes.copied, isHeld: isHeld)
        let keys = TLSTrafficKeys(secret: secret)
        add(name + ": keys", keys.key.span.bytes.copied, isHeld: isHeld)
        add(name + ": protection", of: TLSRecordProtection(secret: secret), isHeld: isHeld)
        switch secret.suite.hashByteCount {
        case 32: add(name + ": HMAC", of: HMAC<SHA256>(key: secret.bytes))
        default: add(name + ": HMAC", of: HMAC<SHA384>(key: secret.bytes))
        }
    }

    private mutating func prepareTLS13(_ suite: TLSCipherSuite) throws {
        var options = TestServer.Options()
        options.suite = suite
        options.applicationProtocol = "http/1.1"
        var server = TestServer(options), handshake = Operation.handshake()
        let hello = try server.serverHello(for: handshake.takeOutput(at: .initial))
        add("handshake stage", server.schedule.current)
        let flight = Array(server.flight().joined())
        var sealing = TestRecords(server.serverHandshake!), writing = TestRecords(server.serverApplication!)
        input(TestRecords.plain(.handshake, hello) + TestRecords.plain(.changeCipherSpec, [1]) + sealing.seal(flight, .handshake))
        input(writing.seal([UInt8](repeating: 7, count: 3000)))
        add("shared secret", server.sharedSecret)
        add("client handshake", server.clientHandshake!)
        add("server handshake", server.serverHandshake!)
        add("client Finished key", server.clientHandshake!.finishedKey.bytes.copied)
        add("server Finished key", server.serverHandshake!.finishedKey.bytes.copied)
        add("client application", server.clientApplication!, isHeld: true)
        add("server application", server.serverApplication!, isHeld: true)
        add("master", server.schedule.current)
    }

    /// A session for a later connection, which is kept while the one it came on is gone.
    private mutating func prepareTicket() throws {
        var options = TestServer.Options()
        options.applicationProtocol = "http/1.1"
        var server = TestServer(options), handshake = Operation.handshake { $0.requestsTickets = true }
        let hello = try server.serverHello(for: handshake.takeOutput(at: .initial)), flight = server.flight()
        try handshake.receive(hello.span.bytes, at: .initial)
        for message in flight {
            try handshake.receive(message.span.bytes, at: .handshake)
            if handshake.status == .certificateDecision { try handshake.acceptCertificate() }
        }
        server.finish(with: handshake.takeOutput(at: .handshake))
        var sealing = TestRecords(server.serverHandshake!), writing = TestRecords(server.serverApplication!)
        input(TestRecords.plain(.handshake, hello) + TestRecords.plain(.changeCipherSpec, [1]) + sealing.seal(Array(flight.joined()), .handshake))
        let ticket = TestServer.Ticket(), key = server.session(ticket).key
        input(writing.seal(ticket.message, .handshake))
        add("key", key, isHeld: true)
        add("resumption master", server.resumptionSecret!.bytes.copied)
        let schedule = TLSKeySchedule(suite: options.suite, preSharedKey: key.span.bytes)
        add("early stage", schedule.current)
        add("binder key", schedule.secret("res binder", transcriptHash: TLSTranscript(suite: options.suite).hash.bytes).bytes.copied)
    }

    private mutating func prepareTLS12(isFinishedBad: Bool = false) throws {
        var options = TLS12TestServer.Options()
        options.applicationProtocol = "http/1.1"
        var server = TLS12TestServer(options), handshake = Operation.handshake()
        let flight = try server.serverHello(for: handshake.takeOutput(at: .initial)) + Array(server.flight().joined())
        try handshake.receive(flight.span.bytes, at: .initial)
        try handshake.acceptCertificate()
        try server.takeKeyExchange(handshake.takeOutput(at: .initial))
        precondition(server.accepts(handshake.takeOutput(at: .handshake)))
        var writing = TLS12TestRecords(server.keys!.server)
        input(TestRecords.plain(.handshake, flight))
        input(TestRecords.plain(.changeCipherSpec, [1]) + writing.seal(isFinishedBad ? [20, 0, 0, 12] + [UInt8](repeating: 1, count: 12) : server.finished(), .handshake))
        input(writing.seal([UInt8](repeating: 7, count: 3000)))
        add("master", of: server.master!)
        for (name, keys) in [("client", server.keys!.client), ("server", server.keys!.server)] {
            add(name + " keys", keys.key.span.bytes.copied, isHeld: true)
            add(name + " schedule", of: AESGCM(key: keys.key.span.bytes.extracting(first: keys.suite.keyByteCount)), isHeld: true)
        }
    }

    private mutating func prepareQUIC() {
        let link = QUICTestLink(tls: Operation.quicTLS)
        link.recorded = []
        precondition(link.connect())
        let server = link.server.tls
        for datagram in link.recorded! {
            input(datagram)
        }
        add("shared secret", server.sharedSecret)
        for (name, secret, isHeld) in [
            ("client handshake", server.clientHandshake!, false), ("server handshake", server.serverHandshake!, false),
            ("client application", server.clientApplication!, true), ("server application", server.serverApplication!, true),
            ("next server application", server.serverApplication!.quicUpdated, true),
        ] {
            add(name, secret.bytes.copied, isHeld: isHeld)
            add(name + ": keys", of: QUICPacketKeys(secret: secret), isHeld: isHeld)
            if !name.hasPrefix("next") { add(name + ": header", of: QUICHeaderProtection(secret: secret), isHeld: isHeld) }
        }
        add("master", server.schedule.current)
    }

    /// The key's DER, and its five secret integers as they're used: limbs, least significant first.
    private mutating func prepareRSA() {
        let der = try! PEM.decode(RSATimingKeys.bits2048A, label: "PRIVATE KEY")
        input(Self.masked(der))
        // PKCS #8: a sequence of the version, the algorithm, and an octet string with PKCS #1's sequence of integers.
        var offset = 0
        func element(entering: Bool = false) -> Range<Int> {
            var count = Int(der[offset + 1])
            offset += 2
            if count >= 0x80 {
                let sizeCount = count - 0x80
                count = der[offset..<(offset + sizeCount)].reduce(0) { $0 << 8 | Int($1) }
                offset += sizeCount
            }
            let contents = offset..<(offset + count)
            if !entering { offset = contents.upperBound }
            return contents
        }
        _ = (element(entering: true), element(), element(), element(entering: true), element(entering: true))
        for name in ["version", "n", "e", "d", "p", "q", "dp", "dq", "qinv"] {
            let value = element()
            guard !["version", "n", "e"].contains(name) else { continue }
            add(name, der[value])
            add(name + ", reversed", der[value].reversed())
            if name == "d" { add("d's digest", SHA256.hash(Array(der[value].suffix(256)).span.bytes).span.bytes.copied) }
        }
    }

    /// The key, and a message with each padding: found as it is, and as it's computed with, in limbs.
    private mutating func prepareRSADecryption() {
        prepareRSA()
        let publicKey = try! RSA.PrivateKey(pemRepresentation: RSATimingKeys.bits2048A).publicKey
        var generator = SplitMix64(seed: 0x5EC2E7)
        for (name, padding) in [("OAEP", RSA.EncryptionPadding.oaep(hash: .sha1)), ("PKCS #1", .pkcs1v15)] {
            let message = (0..<32).map { _ in UInt8(truncatingIfNeeded: generator.next() >> 24) }
            try! input(publicKey.encrypt(message.span.bytes, padding: padding))
            add("message, \(name)", message)
            add("message, \(name), reversed", message.reversed())
        }
    }

    private mutating func preparePKCS12() {
        let file = [UInt8](Data(base64Encoded: PKCS12Fixture.file)!), password = Array(PKCS12Fixture.password.utf8)
        input(Self.masked(password))
        input(file)
        let der = try! PKCS12(file.span.bytes, password: password.span.bytes).privateKeys[0]
        add("password", password)
        add("password, UTF-16", PKCS12Fixture.password.utf16.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] })
        let key = try! P256.PrivateKey(derRepresentation: der.span.bytes).rawRepresentation
        add("key", key)
        add("key, reversed", key.reversed())
    }

    private mutating func preparePrimitive(_ operation: Operation) {
        var generator = SplitMix64(seed: 0x5EC2E7)
        var secret = (0..<operation.secretByteCount).map { _ in UInt8(truncatingIfNeeded: generator.next() >> 24) }
        // Below every curve's order.
        secret[0] = operation.secretByteCount == 66 ? 0 : secret[0] & 0x7F
        input(Self.masked(secret))
        add("secret", secret)
        add("secret, reversed", secret.reversed())
        if secret.count == 66 { add("secret, from its end", Array(secret.reversed().prefix(64)).reversed()) }
        add("secret, 32-bit words", stride(from: 0, to: secret.count - 3, by: 4).flatMap { secret[$0..<($0 + 4)].reversed() })
        add("secret, 64-bit words", stride(from: 0, to: secret.count - 7, by: 8).flatMap { secret[$0..<($0 + 8)].reversed() })
        let key = secret.span.bytes
        switch operation {
        case .hmac, .pbkdf2, .scrypt: add("HMAC state", of: HMAC<SHA256>(key: key))
        case .hkdf: add("Expander", of: HKDF<SHA256>.Expander(salt: Operation.salt.span.bytes, inputKeyMaterial: key))
        case .gcm: add("AES-GCM key", of: AESGCM(key: key))
        case .ctr, .cbc, .quicMask: add("AES key", of: AES(key: key))
        case .p256Sign: addNonce(try! P256.PrivateKey(rawRepresentation: key).deterministicNonces(digest: Operation.digest.span.bytes, hashedWith: SHA256.self, count: 1)[0])
        case .ed25519: add("expanded", SHA512.hash(key).span.bytes.copied)
        case .hpke:
            var sender = HPKE.Sender(recipientKey: try! P256.PrivateKey(rawRepresentation: key).publicKey, aead: .aes256GCM, info: RawSpan(), ephemeralKey: Operation.otherKey)
            input(sender.encapsulatedKey)
            add("context", of: sender.context.value!)
            input(sender.seal(Operation.digest.span.bytes, authenticating: RawSpan()))
        case .hpkeSeal:
            let sender = HPKE.Sender(recipientKey: Operation.otherKey.publicKey, aead: .aes256GCM, info: RawSpan(), ephemeralKey: try! P256.PrivateKey(rawRepresentation: key))
            add("context", of: sender.context.value!)
        case .mlkem:
            let privateKey = try! MLKEM768.PrivateKey(seedRepresentation: key)
            privateKey.withExpandedRepresentation { add("packed secret", $0.extracting(0..<1152).copied) }
            let sealed = privateKey.publicKey.encapsulate()
            input(sealed.ciphertext.span.bytes.copied)
            add("shared secret", sealed.sharedSecret.span.bytes.copied)
            input(privateKey.publicKey.rawBytes.span.bytes.copied)
            add("encapsulated", privateKey.publicKey.encapsulate(message: Operation.message(key)).sharedSecret.span.bytes.copied)
        case .pem:
            // Two keys' blocks, of which the second is nobody's, and then one that isn't Base64 to its end.
            let privateKey = try! P256.PrivateKey(rawRepresentation: key)
            let text = privateKey.pemRepresentation
            var broken = Array(text.utf8)
            broken[broken.count - 40] = 0x21
            lines[0] = "input\t" + Self.hex(Self.masked(Array((text + text).utf8)))
            input(Self.masked(Array(text.utf8) + broken))
        case .rsaEncrypt: input(try! RSA.PrivateKey(pemRepresentation: RSATimingKeys.bits2048A).publicKey.derRepresentation)
        case .tripleDES: TripleDES(key: key).rounds.withUnsafeBytes { add("round keys", Array($0)) }
        default: break
        }
    }
}

private extension Preparation {
    mutating func addNonce(_ nonce: [UInt8]) {
        add("nonce", nonce)
        add("nonce, reversed", nonce.reversed())
    }
}

private extension RawSpan {
    var copied: [UInt8] { withUnsafeBytes { Array($0) } }
}

// MARK: - This process

extension Operation {
    static let salt = [UInt8](repeating: 0x53, count: 16)
    static let digest = (0..<32).map { UInt8($0) }
    /// The other side's, of no interest.
    static let otherKey = try! HPKE.deriveKey(from: digest.span.bytes)

    /// What `encapsulate` encapsulates: half the secret.
    static func message(_ secret: RawSpan) -> SIMD4<UInt64> { SIMD4((0..<4).map { secret.unsafeLoadUnaligned(fromByteOffset: 8 * $0, as: UInt64.self) }) }

    /// - Parameter configure: For what isn't in every connection.
    static func handshake(_ configure: (inout TLSClientConfiguration) -> Void = { _ in }) -> TLSClientHandshake {
        var configuration = TLSClientConfiguration(serverName: "example.com", applicationProtocols: [Array("http/1.1".utf8)], offersPostQuantumKeyExchange: false)
        configure(&configuration)
        var generator = SplitMix64(seed: 0x7154)
        return TLSClientHandshake(configuration, using: &generator)
    }

    static var quicTLS: TLSClientConfiguration { QUICTestLink.tlsConfiguration(offersPostQuantumKeyExchange: false) }

    /// Runs with what the other process made; `reach` names a phase and has memory scanned there.
    func perform(_ inputs: [[UInt8]], _ reach: (String) -> Void) {
        switch self {
        case .tls13, .tls13AES256, .tls13ChaCha: Self.tls13(inputs, reach)
        case .tls13Unread: Self.tls13Refused(inputs)
        case .tls12: Self.tls12(inputs, reach)
        case .tls12Failed: Self.tls12Failed(inputs, reach)
        case .ticket: Self.ticket(inputs, reach)
        case .quic: Self.quic(inputs, isClosed: false, reach)
        case .quicClosed: Self.quic(inputs, isClosed: true, reach)
        default:
            // The secret in the clear, for as long as the operation lasts.
            var secret = Preparation.masked(inputs[0])
            Self.primitive(self, secret.span.bytes, Array(inputs.dropFirst()))
            secureZero(&secret)
        }
    }

    @inline(never) private static func tls13(_ inputs: [[UInt8]], _ reach: (String) -> Void) {
        var connection = TLSClientConnection(handshake())
        var output = [UInt8](repeating: 0, count: 1 << 16)
        let request: [UInt8] = [1, 2, 3], input0 = inputs[0], input1 = inputs[1]
        output.withOutputRawSpan { span in
            try! connection.write(into: &span)
            _ = try! connection.receive(input0.span.bytes, into: &span)
            try! connection.acceptCertificate()
            try! connection.write(request.span.bytes, into: &span)
            _ = try! connection.receive(input1.span.bytes, into: &span)
            precondition(connection.status == .connected)
        }
        reach("connected")
    }

    /// Once a ticket is taken only its key is left, and that's gone with the connection that was made with it.
    @inline(never) private static func ticket(_ inputs: [[UInt8]], _ reach: (String) -> Void) {
        var tickets = giveTickets(inputs)
        precondition(tickets.count == 1)
        reach("connected")
        resume(tickets.removeLast())
    }

    @inline(never) private static func giveTickets(_ inputs: [[UInt8]]) -> [TLSSessionTicket] {
        var connection = TLSClientConnection(handshake { $0.requestsTickets = true })
        var output = [UInt8](repeating: 0, count: 1 << 16)
        let input0 = inputs[0], input1 = inputs[1]
        output.withOutputRawSpan { span in
            try! connection.write(into: &span)
            _ = try! connection.receive(input0.span.bytes, into: &span)
            try! connection.acceptCertificate()
            try! connection.write(into: &span)
            _ = try! connection.receive(input1.span.bytes, into: &span)
        }
        return connection.takeTickets(at: 0)
    }

    @inline(never) private static func resume(_ ticket: consuming TLSSessionTicket) {
        var connection = TLSClientConnection(handshake { configuration in
            let isOffered = configuration.resume(ticket, now: 1)
            precondition(isOffered)
        })
        var output = [UInt8](repeating: 0, count: 1 << 16)
        output.withOutputRawSpan { span in _ = try! connection.write(into: &span) }
    }

    @inline(never) private static func tls13Refused(_ inputs: [[UInt8]]) {
        var connection = TLSClientConnection(handshake())
        var output = [UInt8](repeating: 0, count: 1 << 16)
        let input0 = inputs[0]
        output.withOutputRawSpan { span in
            try! connection.write(into: &span)
            _ = try! connection.receive(input0.span.bytes, into: &span)
            connection.rejectCertificate(.unknownCA)
            try! connection.write(into: &span)
        }
    }

    @inline(never) private static func tls12(_ inputs: [[UInt8]], _ reach: (String) -> Void) {
        var connection = TLSClientConnection(handshake())
        var output = [UInt8](repeating: 0, count: 1 << 16)
        let request: [UInt8] = [1, 2, 3], input0 = inputs[0], input1 = inputs[1], input2 = inputs.last!
        output.withOutputRawSpan { span in
            try! connection.write(into: &span)
            _ = try! connection.receive(input0.span.bytes, into: &span)
            try! connection.acceptCertificate()
            try! connection.write(into: &span)
            _ = try! connection.receive(input1.span.bytes, into: &span)
            try! connection.write(request.span.bytes, into: &span)
            _ = try! connection.receive(input2.span.bytes, into: &span)
            precondition(connection.status == .connected)
        }
        reach("connected")
    }

    /// The server's Finished is wrong: nothing may be left while the connection's still there.
    @inline(never) private static func tls12Failed(_ inputs: [[UInt8]], _ reach: (String) -> Void) {
        var connection = TLSClientConnection(handshake())
        var output = [UInt8](repeating: 0, count: 1 << 16)
        let input0 = inputs[0], input1 = inputs[1]
        output.withOutputRawSpan { span in
            try! connection.write(into: &span)
            _ = try! connection.receive(input0.span.bytes, into: &span)
            try! connection.acceptCertificate()
            try! connection.write(into: &span)
            _ = try? connection.receive(input1.span.bytes, into: &span)
            try! connection.write(into: &span)
            precondition(connection.status == .failed)
        }
        reach("failed")
    }

    /// The datagrams recorded, 5 ms apart: as the client that they were for, down to its random numbers.
    @inline(never) private static func quic(_ inputs: [[UInt8]], isClosed: Bool, _ reach: (String) -> Void) {
        var generator = SplitMix64(seed: 1), now: UInt64 = 1_000_000_000
        var client = QUICClientConnection(quicTLS, QUICConfiguration(), now: now, using: &generator)
        var buffer = [UInt8](repeating: 0, count: 2048)
        func pump() {
            while let event = client.nextEvent() {
                if event == .certificateDecision { client.acceptCertificate(now: now) }
            }
            while buffer.withUnsafeMutableBytes({ bytes in
                var span = MutableRawSpan(_unsafeBytes: bytes)
                return client.nextDatagram(into: &span, now: now)
            }) > 0 {}
        }
        pump()
        for input in inputs {
            var input = input
            now += 5_000_000
            input.withUnsafeMutableBytes { bytes in
                var span = MutableRawSpan(_unsafeBytes: bytes)
                client.receive(&span, now: now)
            }
            pump()
        }
        precondition(client.isConfirmed)
        if isClosed {
            // Closed, and its time to wait over: nothing may be left while the connection's still there.
            client.close(code: 1, now: now)
            pump()
            now += 60_000_000_000
            client.timeout(now: now)
            precondition(client.nextTimeout == nil)
            reach("ended")
            return
        }
        reach("connected")
    }

    @inline(never) private static func primitive(_ operation: Operation, _ secret: RawSpan, _ others: [[UInt8]]) {
        let first = others.first ?? [], second = others.last ?? []
        var key = InlineArray<32, UInt8>(repeating: 0), sink: UInt8 = 0
        let message = [UInt8](repeating: 0x6D, count: 1024), nonce = [UInt8](repeating: 9, count: 12), iv = [UInt8](repeating: 7, count: 16)
        func derived(_ body: (inout MutableRawSpan) -> Void) {
            var raw = key.mutableBytes
            body(&raw)
        }
        func inPlace(_ body: (inout MutableRawSpan) -> Void) {
            var message = message
            var raw = message.mutableBytes
            body(&raw)
        }
        ProcessScan.markCaller()
        switch operation {
        case .hmac: derived { HMAC<SHA256>.authenticationCode(for: message.span.bytes, key: secret, into: &$0) }
        case .hkdf: derived { HKDF<SHA256>.Expander(salt: salt.span.bytes, inputKeyMaterial: secret).expand(info: iv.span.bytes, into: &$0) }
        case .pbkdf2: derived { PBKDF2.deriveKey(SHA256.self, password: secret, salt: salt.span.bytes, iterations: 100, into: &$0) }
        case .scrypt:
            var scratch = try! [UInt8](repeating: 0, count: Scrypt.scratchByteCount(cost: 64, blockSize: 2, parallelism: 1))
            derived { output in
                var raw = scratch.mutableBytes
                try! Scrypt.deriveKey(password: secret, salt: salt.span.bytes, cost: 64, blockSize: 2, parallelism: 1, scratch: &raw, into: &output)
            }
        case .blake2s:
            var hash = BLAKE2s(key: secret)
            hash.update(message.span.bytes)
            sink ^= hash.finalize()[0]
        case .blake2sp:
            var hash = BLAKE2sp(key: secret)
            hash.update(message.span.bytes)
            sink ^= hash.finalize()[0]
        case .gcm:
            inPlace {
                ProcessScan.markCaller()
                var cipher = AESGCM(key: secret)
                sink ^= cipher.seal(&$0, nonce: nonce.span.bytes, authenticating: iv.span.bytes)[0]
                cipher.wipe()
            }
        case .chacha:
            inPlace {
                ProcessScan.markCaller()
                var cipher = ChaCha20Poly1305(key: secret)
                sink ^= cipher.seal(&$0, nonce: nonce.span.bytes, authenticating: iv.span.bytes)[0]
                cipher.wipe()
            }
        case .ctr:
            inPlace {
                ProcessScan.markCaller()
                var counter = AES.Counter(bigEndian32BitCounterIn: iv.span.bytes), cipher = AES(key: secret)
                cipher.counterMode(&$0, counter: &counter)
                cipher.wipe()
            }
        case .cbc:
            inPlace {
                ProcessScan.markCaller()
                var decryptor = AES.CBCDecryptor(key: secret, iv: iv.span.bytes)
                decryptor.decrypt(message.span.bytes, into: &$0)
                decryptor.wipe()
            }
        case .quicMask:
            var protection = QUICHeaderProtection(key: secret, suite: .aes256GCMSHA384)
            sink ^= UInt8(truncatingIfNeeded: protection.mask(sample: iv.span.bytes))
        case .p256Sign:
            var key = try! P256.PrivateKey(rawRepresentation: secret)
            sink ^= key.signature(digest: digest.span.bytes, hashedWith: SHA256.self).rawBytes[0]
            key.wipe()
        case .p384Sign:
            var key = try! P384.PrivateKey(rawRepresentation: secret)
            sink ^= key.signature(digest: digest.span.bytes, hashedWith: SHA384.self).rawBytes[0]
            key.wipe()
        case .p521Sign:
            var key = try! P521.PrivateKey(rawRepresentation: secret)
            sink ^= key.signature(digest: digest.span.bytes, hashedWith: SHA512.self).rawBytes[0]
            key.wipe()
        case .p256ECDH:
            var key = try! P256.PrivateKey(rawRepresentation: secret)
            sink ^= key.sharedSecret(with: P256.PrivateKey().publicKey)[0]
            key.wipe()
        case .p384ECDH:
            var key = try! P384.PrivateKey(rawRepresentation: secret)
            sink ^= key.sharedSecret(with: P384.PrivateKey().publicKey)[0]
            key.wipe()
        case .p521ECDH:
            var key = try! P521.PrivateKey(rawRepresentation: secret)
            sink ^= key.sharedSecret(with: P521.PrivateKey().publicKey)[0]
            key.wipe()
        case .x25519:
            var key = try! X25519.PrivateKey(rawRepresentation: secret)
            sink ^= try! key.sharedSecret(with: X25519.PrivateKey().publicKey)[0]
            key.wipe()
        case .ed25519: sink ^= try! Ed25519.PrivateKey(rawRepresentation: secret).signature(for: message.span.bytes)[0]
        case .rsaSign:
            let key = try! RSA.PrivateKey(derRepresentation: secret)
            sink ^= try! key.signature(for: message.span.bytes, digestAlgorithm: .sha256)[0]
            sink ^= try! key.pssSignature(for: message.span.bytes, parameters: .init(digestAlgorithm: .sha256))[0]
        case .rsaDecrypt:
            // Both messages, and each ciphertext as the other's kind: refused, and the message that stands for one that isn't padded right.
            let key = try! RSA.PrivateKey(derRepresentation: secret)
            sink ^= UInt8(try! key.decrypt(first.span.bytes, padding: .oaep(hash: .sha1)).byteCount)
            sink ^= UInt8(try! key.decrypt(second.span.bytes, padding: .pkcs1v15).byteCount)
            sink ^= (try? key.decrypt(second.span.bytes, padding: .oaep(hash: .sha1))) == nil ? 1 : 2
            sink ^= UInt8(truncatingIfNeeded: try! key.decrypt(first.span.bytes, padding: .pkcs1v15).byteCount)
        case .rsaEncrypt:
            let key = try! RSA.PublicKey(derRepresentation: first.span.bytes)
            sink ^= try! key.encrypt(secret, padding: .oaep(hash: .sha256))[0]
            sink ^= try! key.encrypt(secret, padding: .pkcs1v15)[0]
        case .hpke:
            var key = try! P256.PrivateKey(rawRepresentation: secret)
            var recipient = try! HPKE.Recipient(privateKey: key, aead: .aes256GCM, info: RawSpan(), encapsulatedKey: first.span.bytes)
            sink ^= try! recipient.open(second.span.bytes, authenticating: RawSpan())[0]
            key.wipe()
        case .hpkeSeal:
            var key = try! P256.PrivateKey(rawRepresentation: secret)
            var sender = HPKE.Sender(recipientKey: otherKey.publicKey, aead: .aes256GCM, info: RawSpan(), ephemeralKey: key)
            sink ^= sender.seal(message.span.bytes, authenticating: RawSpan())[0]
            key.wipe()
        case .mlkem:
            let key = try! MLKEM768.PrivateKey(seedRepresentation: secret)
            var shared = try! key.decapsulate(first.span.bytes)
            sink ^= shared[0]
            secureZero(&shared)
            var sealed = try! MLKEM768.PublicKey(rawRepresentation: second.span.bytes).encapsulate(message: Self.message(secret))
            sink ^= sealed.sharedSecret[0]
            secureZero(&sealed.sharedSecret)
        case .pem:
            for input in 0..<2 {
                var text = input == 0 ? secret.copied : Preparation.masked(first)
                if var key = try? P256.PrivateKey(pemRepresentation: String(decoding: text, as: UTF8.self)) { key.wipe() }
                if var der = try? PrivateKeyPEM.decode(text.span.bytes, password: nil) { secureZero(&der) }
                secureZero(&text)
            }
        case .pkcs12:
            var file = try! PKCS12(first.span.bytes, password: secret)
            sink ^= file.privateKeys[0][0]
            file.clearPrivateKeys()
        case .tripleDES:
            var cipher = TripleDES(key: secret)
            sink ^= UInt8(truncatingIfNeeded: cipher.decrypt(7))
            cipher.clear()
        case .hash:
            sink ^= HashAlgorithm.sha256.hash(secret).bytes.byte(at: 0) ^ HashAlgorithm.sha512.hash(secret).bytes.byte(at: 0)
            var hasher = HashAlgorithm.Hasher(.sha256)
            hasher.update(secret)
            sink ^= hasher.finalize().bytes.byte(at: 0)
            hasher.wipe()
        case .keyCache:
            // Values, kept in the cache's own memory, which grows.
            let cache = KeyDerivationCache<Int, InlineArray<32, UInt8>>(capacity: 8) { secureZero(&$0) }
            for id in 0..<12 {
                sink ^= cache.keys(for: id) { InlineArray { secret.byte(at: $0) } }[0]
            }
        case .secretBytes: sink ^= SecretBytes(copying: secret).withBytes { $0.byte(at: 0) }
        case .tls13, .tls13AES256, .tls13ChaCha, .tls13Unread, .tls12, .tls12Failed, .ticket, .quic, .quicClosed: break
        }
        blackHole(sink ^ key[0])
    }

    @inline(never) @_optimize(none) private static func blackHole(_: UInt8) {}
}
