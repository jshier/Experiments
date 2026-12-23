internal import Bytes
internal import BytesCrypto
internal import BytesQUIC
internal import BytesTLS
internal import Darwin
internal import HTTP2
internal import HTTP3
internal import HTTPBytes

/// `-k`, `--cacert`, and what's offered to the server.
public struct TLSOptions: Sendable {
    /// Whether the server's certificate must be good, and its own (`-k` says no).
    public var verifies = true
    /// `--cacert`, `CURL_CA_BUNDLE`, `SSL_CERT_FILE`: PEM files of the roots trusted; empty for the system's.
    public var rootFiles: [[UInt8]] = []
    /// `--http1.1`, `--no-alpn`: what the server may choose HTTP/2 from.
    public var offersHTTP2 = false
    public var offersProtocols = true
    /// `--tlsv1.2`, `--tlsv1.3`: the oldest version accepted; `--tls-max`: the newest offered.
    public var minimumVersion = SecureVersion.tls1_2
    public var maximumVersion = SecureVersion.tls1_3

    /// The roots macOS keeps in a file, Mozilla's, which its own curl uses. Those an administrator adds to the keychain aren't
    /// in it: they need `--cacert`.
    static let systemRootFile = [UInt8]("/etc/ssl/cert.pem".utf8)

    public init() {}
}

/// A version of TLS. (curl's options name the first two, which swurl doesn't have.)
public enum SecureVersion: Int, Sendable, Comparable {
    case tls1_0, tls1_1, tls1_2, tls1_3

    public static func <(a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// The roots, read when the first server must be checked and kept for the rest.
struct TrustedRoots {
    private var verifier: CertificateVerifier?
    /// The files it was made from.
    private var rootFiles: [[UInt8]] = []

    private func unusable(_ message: String) -> Connection.CertificateRefusal {
        Connection.CertificateRefusal(reason: TransferError(.caCertificateFile, message), alert: .internalError)
    }

    mutating func verify(_ chain: [[UInt8]], host: RawSpan, _ options: TLSOptions) throws(Connection.CertificateRefusal) {
        if verifier == nil || rootFiles != options.rootFiles {
            var store = TrustStore()
            for path in options.rootFiles.isEmpty ? [TLSOptions.systemRootFile] : options.rootFiles {
                let name = String(decoding: path, as: UTF8.self)
                let descriptor = SystemFile.open(path, O_RDONLY)
                var contents: [UInt8] = []
                guard descriptor >= 0, SystemFile.readAll(descriptor, into: &contents) == .loaded else {
                    if descriptor >= 0 { close(descriptor) }
                    throw unusable("error adding trust anchors from file: \(name)")
                }
                close(descriptor)
                do { try store.add(pem: contents) } catch { throw unusable("error adding trust anchors from file: \(name)") }
            }
            guard store.count > 0 else { throw unusable("error adding trust anchors: no certificate found") }
            verifier = CertificateVerifier(trustStore: store)
            rootFiles = options.rootFiles
        }
        do { try verifier!.verify(chain: chain, host: host, unixTime: Int(Timestamp.now.seconds)) } catch {
            throw Connection.CertificateRefusal(reason: error.transferError(host: host), alert: error.alert)
        }
    }
}

extension CertificateError {
    /// curl's exit code and words for a server that can't be trusted.
    func transferError(host: RawSpan) -> TransferError {
        let name = String(decoding: [UInt8](copying: host), as: UTF8.self)
        let reason = if case .hostNameMismatch = self {
            "SSL: no alternative certificate subject name matches target host name '\(name)'"
        } else {
            "SSL certificate problem: \(description)"
        }
        return TransferError(.peerVerificationFailed, reason + """

        More details here: https://curl.se/docs/sslcerts.html

        swurl failed to verify the legitimacy of the server and therefore could not
        establish a secure connection to it. To learn more about this situation and
        how to fix it, please visit the webpage mentioned above.
        """)
    }

    /// The alert the server is told.
    var alert: TLSAlert {
        switch self {
        case .expired, .notYetValid: .certificateExpired
        case .unableToGetLocalIssuer, .selfSigned, .selfSignedInChain: .unknownCA
        default: .badCertificate
        }
    }
}

extension TLSClientError {
    /// curl's words, near enough: OpenSSL's codes say nothing more.
    func connectError() -> TransferError {
        switch self {
        case .unsupportedServerVersion:
            TransferError(.tlsConnectError, "TLS connect error: the server speaks no version of TLS that was offered (swurl has 1.2 and 1.3)")
        case let .peerAlert(alert): TransferError(.tlsConnectError, "TLS connect error: the server refused: \(alert)")
        case .truncated: TransferError(.tlsConnectError, "TLS connect error: unexpected eof while reading")
        case let .failed(alert): TransferError(.tlsConnectError, "TLS connect error: \(alert)")
        }
    }
}

// MARK: - TLS on a connection

/// TLS's side of a connection: its state, what has come and is still to be opened, and what's sealed and still to be sent. Apart
/// from the connection, so that one without TLS pays nothing for it.
final class SecureState {
    var session: TLSClientConnection
    var encrypted: ByteBuffer
    var outgoing: ByteBuffer

    init(_ configuration: TLSClientConfiguration, receiving: Int, sending: Int) {
        session = TLSClientConnection(configuration)
        encrypted = ByteBuffer(capacity: receiving)
        outgoing = ByteBuffer(capacity: sending)
    }
}

extension Connection {
    /// How often in a row ciphertext may come without any data in it.
    private static let maximumFruitlessReceiveCount = 1000
    /// The least ciphertext worth asking for: a whole record and some.
    private static let encryptedCapacity = 32 << 10
    /// Plaintext sealed at once, and the room its records need.
    static let sealedByteCount = 64 << 10
    private static let outgoingCapacity = sealedByteCount + 2048

    /// The TLS handshake.
    ///
    /// - Parameter verify: Judges the server's certificates: throws the reason to go no further.
    func secure(
        _ configuration: TLSClientConfiguration, until deadline: Deadline, verify: ([[UInt8]]) throws(CertificateRefusal) -> Void
    ) throws(TransferError) {
        tls = SecureState(configuration, receiving: Self.encryptedCapacity, sending: Self.outgoingCapacity)
        received.reserveCapacity(Self.encryptedCapacity)
        while tls!.session.status != .connected {
            do throws(SocketFailure) {
                try flushSecure(until: deadline)
                if !deadline.isNone, now() >= deadline.time { throw .timedOut }
                if tls!.session.status == .certificateDecision {
                    do throws(CertificateRefusal) { try verify(tls!.session.certificateChain) } catch {
                        tls!.session.rejectCertificate(error.alert)
                        try? flushSecure(until: deadline)
                        throw .transfer(error.reason)
                    }
                    do throws(TLSClientError) { try tls!.session.acceptCertificate() } catch { throw .tls(error) }
                    // What came with the certificate, and wasn't read until it was judged.
                    if tls!.encrypted.isEmpty { continue }
                } else if try receiveEncrypted(until: deadline) == 0 {
                    throw .tls(.truncated)
                }
                _ = try openRecords()
            } catch {
                if case .tls = error { try? flushSecure(until: deadline) }
                switch error {
                case let .transfer(reason): throw reason
                case let .tls(failure): throw failure.connectError()
                case .timedOut: throw TransferError(.timedOut, "SSL connection timeout")
                case let .system(code), let .source(code):
                    throw TransferError(.tlsConnectError, "TLS connect error: \(code == 0 ? "unexpected eof while reading" : systemMessage(code))", systemError: code)
                }
            }
        }
        // The client's last message stays for the request to take along.
    }

    /// Why a chain wasn't accepted, for the user and for the server.
    struct CertificateRefusal: Error {
        var reason: TransferError
        var alert: TLSAlert
    }

    /// Whether the next request can go out on it.
    var isReadyForAnotherRequest: Bool {
        if let http3 { return http3.isReadyForAnotherStream }
        return http2 == nil ? isQuiet : isReadyForAnotherStream
    }

    /// Whether it's of no use after the response just read.
    var isSpent: Bool {
        if let http3 { return http3.connection.isClosingOrFailed || http3.session.quic.error != nil }
        if let http2 { return http2.connection.isClosingOrFailed }
        return !received.isEmpty
    }

    /// `HTTP/2`, if that's what the server chose.
    var isHTTP2: Bool { tls?.session.applicationProtocol == [0x68, 0x32] }

    // MARK: Receiving

    /// Opens the records that have come whole, into ``received``.
    ///
    /// - Returns: The bytes added.
    func openRecords() throws(SocketFailure) -> Int {
        guard !tls!.encrypted.isEmpty else { return 0 }
        let before = received.unreadByteCount
        while true {
            let progress: TransformProgress
            do {
                progress = try Self.open(&tls!.session, tls!.encrypted, into: &received)
            } catch { throw .tls(error) }
            tls!.encrypted.consume(progress.consumed)
            // Room for less than a record: more, unless something is there already to be used first.
            guard progress.status == .needsOutput, received.unreadByteCount == before else { break }
            received.reserveCapacity(received.capacity &* 2)
        }
        return received.unreadByteCount &- before
    }

    private static func open(_ session: inout TLSClientConnection, _ encrypted: borrowing ByteBuffer, into buffer: inout ByteBuffer) throws(TLSClientError) -> TransformProgress {
        try buffer.fill { output throws(TLSClientError) in try session.receive(encrypted.unread, into: &output) }
    }

    /// Whether a record has come whole and waits to be opened (there was no room for it): the socket says nothing of it.
    var hasWholeRecord: Bool {
        guard let tls, tls.encrypted.unreadByteCount >= 5 else { return false }
        return tls.encrypted.unreadByteCount >= 5 &+ Int(Self.recordByteCount(tls.encrypted))
    }

    /// The length in the header at the buffer's start.
    private static func recordByteCount(_ encrypted: borrowing ByteBuffer) -> UInt16 {
        UInt16(encrypted.unread.byte(at: 3)) << 8 | UInt16(encrypted.unread.byte(at: 4))
    }

    /// As `receive(until:)`, through TLS.
    func receiveSecure(until deadline: Deadline) throws(SocketFailure) -> Int {
        var fruitless = 0
        while true {
            let count = try openRecords()
            if count > 0 { return count }
            if tls!.session.status == .peerClosed { return 0 }
            // Records that carry nothing (tickets, key updates, empty ones) are few in an honest connection.
            fruitless += 1
            guard fruitless < Self.maximumFruitlessReceiveCount else { throw .tls(.failed(.unexpectedMessage)) }
            // An answer to a key update, for instance.
            if tls!.session.hasPendingOutput, tls!.session.status == .connected, tls!.outgoing.isEmpty { try flushSecure(until: deadline) }
            // Whoever sends without end may be sending nothing of use, and never lets this wait.
            if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            guard try receiveEncrypted(until: deadline) > 0 else {
                do { try tls!.session.receiveEnd() } catch { throw .tls(error) }
                return 0
            }
        }
    }

    // MARK: Sending

    /// Sends what's sealed and what the connection itself has to say.
    func flushSecure(until deadline: Deadline) throws(SocketFailure) {
        while true {
            if tls!.outgoing.isEmpty {
                guard tls!.session.hasPendingOutput else { return }
                try seal(RawSpan(), RawSpan())
                if tls!.outgoing.isEmpty { return }
            }
            try sendSealed(until: deadline)
        }
    }

    /// One `send` of what's sealed; -1 with `errno`.
    private func sendSealedOnce() -> Int {
        let state = tls!
        return Self.send(state.outgoing, to: descriptor)
    }

    private static func send(_ buffer: borrowing ByteBuffer, to descriptor: Int32) -> Int {
        // Unsafe: `send` reads the buffer's unread bytes. Safe: it's given their count.
        buffer.unread.withUnsafeBytes { unsafe Darwin.send(descriptor, $0.baseAddress, $0.count, MSG_NOSIGNAL) }
    }

    private func sendSealed(until deadline: Deadline) throws(SocketFailure) {
        while !tls!.outgoing.isEmpty {
            let count = sendSealedOnce()
            if count >= 0 {
                tls!.outgoing.consume(count)
                continue
            }
            switch errno {
            case EINTR: continue
            case EAGAIN: guard waitUntilReady(descriptor, for: Int16(POLLOUT), deadline) != 0 else { throw .timedOut }
            case let error: throw .system(error)
            }
        }
    }

    /// Seals as much of both as fits.
    ///
    /// - Returns: The plaintext bytes taken.
    @discardableResult
    private func seal(_ head: RawSpan, _ body: RawSpan) throws(SocketFailure) -> Int {
        do {
            return try Self.seal(&tls!.session, head, body, into: &tls!.outgoing)
        } catch { throw .tls(error) }
    }

    private static func seal(_ session: inout TLSClientConnection, _ head: RawSpan, _ body: RawSpan, into buffer: inout ByteBuffer) throws(TLSClientError) -> Int {
        try buffer.fill { output throws(TLSClientError) in
            var consumed = try session.write(head, into: &output).consumed
            if consumed == head.byteCount, body.byteCount > 0 { consumed &+= try session.write(body, into: &output).consumed }
            return consumed
        }
    }

    /// Sends all of both through TLS.
    func sendSecure(_ head: RawSpan, _ body: RawSpan, until deadline: Deadline) throws(SocketFailure) {
        var sent = 0
        let total = head.byteCount &+ body.byteCount
        while sent < total {
            let fromHead = Swift.min(sent, head.byteCount)
            sent &+= try seal(head.extracting(droppingFirst: fromHead), body.extracting(droppingFirst: sent &- fromHead))
            try sendSealed(until: deadline)
        }
    }

    /// As `sendAvailable`, through TLS: bytes count as sent once they're sealed, and what the socket didn't take is ``hasUnsent``.
    /// -1 with `EAGAIN` while an earlier batch is still waiting.
    func sendAvailableSecurely(_ head: RawSpan, _ body: RawSpan) throws(SocketFailure) -> Int {
        guard pushSealed() else { return -1 }
        let count = try seal(head, body)
        _ = pushSealed()
        errno = 0
        return count
    }

    /// Seals a piece, first giving the socket the batch before it if there's no room; -1 with `errno` if it doesn't take that.
    func sealGathered(_ head: RawSpan, _ body: RawSpan) throws(SocketFailure) -> Int {
        if tls!.outgoing.availableCapacity < Self.leastSealingRoom { guard pushSealed() else { return -1 } }
        return try seal(head, body)
    }

    /// A record of the largest size, and a head's.
    private static let leastSealingRoom = 18 << 10

    /// What there is, opened, without waiting: 0 at the end or on a failure, -1 when nothing has come.
    func receiveSecurelyNow() -> Int {
        while true {
            let count = receiveEncryptedAvailable(MSG_DONTWAIT)
            guard count > 0 else { return count == 0 || errno != EAGAIN ? 0 : -1 }
            guard let opened = try? openRecords(), tls!.session.status == .connected else { return 0 }
            if opened > 0 { return opened }
        }
    }

    /// Sealed bytes the socket hasn't taken.
    var hasUnsent: Bool { tls.map { !$0.outgoing.isEmpty } ?? false }

    /// Gives the socket what's sealed.
    ///
    /// - Returns: Whether it took all of it; if not, `errno` says why.
    func pushSealed() -> Bool {
        guard tls != nil else { return true }
        while !tls!.outgoing.isEmpty {
            let count = sendSealedOnce()
            guard count >= 0 else { return false }
            tls!.outgoing.consume(count)
        }
        return true
    }

    /// Whether nothing but the protocol's own messages (session tickets) has come since the last response.
    var isQuietSecurely: Bool {
        while true {
            let count = receiveEncryptedAvailable(MSG_DONTWAIT)
            if count < 0 { return errno == EAGAIN && tls!.encrypted.isEmpty && received.isEmpty && tls!.session.status == .connected }
            guard count > 0, let opened = try? openRecords(), opened == 0, tls!.session.status == .connected else { return false }
        }
    }
}

extension Connection {
    /// For `-v`.
    var tlsSummary: String {
        let chosen = (http3 != nil ? http3!.session.quic.applicationProtocol : tls?.session.applicationProtocol).map { String(decoding: $0, as: UTF8.self) } ?? "none"
        if let older = tls?.session.tls12CipherSuite {
            // OpenSSL's names, which curl shows.
            let suite = switch older {
            case .ecdheECDSAWithAES128GCMSHA256: "ECDHE-ECDSA-AES128-GCM-SHA256"
            case .ecdheECDSAWithAES256GCMSHA384: "ECDHE-ECDSA-AES256-GCM-SHA384"
            case .ecdheRSAWithAES128GCMSHA256: "ECDHE-RSA-AES128-GCM-SHA256"
            case .ecdheRSAWithAES256GCMSHA384: "ECDHE-RSA-AES256-GCM-SHA384"
            case .ecdheRSAWithChaCha20Poly1305SHA256: "ECDHE-RSA-CHACHA20-POLY1305"
            case .ecdheECDSAWithChaCha20Poly1305SHA256: "ECDHE-ECDSA-CHACHA20-POLY1305"
            }
            return "SSL connection using TLSv1.2 / \(suite), ALPN: \(chosen)"
        }
        let suite = switch http3 != nil ? http3!.session.quic.cipherSuite : tls?.session.cipherSuite {
        case .aes128GCMSHA256: "TLS_AES_128_GCM_SHA256"
        case .aes256GCMSHA384: "TLS_AES_256_GCM_SHA384"
        case .chaCha20Poly1305SHA256: "TLS_CHACHA20_POLY1305_SHA256"
        case nil: "none"
        }
        return "SSL connection using TLSv1.3 / \(suite), ALPN: \(chosen)"
    }
}
