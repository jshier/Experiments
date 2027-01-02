internal import Bytes
internal import BytesCrypto
internal import BytesQUIC
internal import BytesSockets
package import BytesTLS
internal import Darwin
internal import FileBytes
internal import HTTP2
internal import HTTP3
internal import HTTPBytes

/// `-k`, `--cacert`, and what's offered to the server.
public struct TLSOptions: Sendable, Equatable {
    /// Whether the server's certificate must be good, and its own (`-k` says no).
    public var verifies = true
    /// `--cacert`, `CURL_CA_BUNDLE`, `SSL_CERT_FILE`: PEM files of the roots trusted; empty for the system's.
    public var rootFiles: [[UInt8]] = []
    /// `--capath`, `SSL_CERT_DIR`: folders with a root in each file, named as `openssl rehash` does.
    public var rootDirectories: [[UInt8]] = []
    /// `--ca-native`: whether macOS is asked about a server the named roots don't vouch for. (Without named ones it always is, unless there are revocation lists.)
    public var asksSystem = false
    /// `--crlfile`: a PEM file of the revocation lists every certificate but the root's must have one of, or `nil` for no such check.
    public var revocationFile: [UInt8]?
    /// `--cert-status`: whether the server must send word from its certificate's issuer that the certificate is good, even with `-k`.
    public var asksStatus = false
    /// `--pinnedpubkey`, or empty: the keys the server may have, asked for even with `-k`.
    public var pinnedKey: [UInt8] = []
    /// `-E`: who the client is, for a server that asks.
    public var clientCertificate: ClientCertificate?
    /// `--ciphers`, `--tls13-ciphers`, `--curves`.
    public var choices = TLSChoices()
    /// `--http1.1`, `--no-alpn`: what the server may choose HTTP/2 from.
    public var offersHTTP2 = false
    public var offersProtocols = true
    /// Whether a later connection may go on with this one's session, and this one with an earlier one's (`--no-sessionid` says no).
    public var keepsSessions = true
    /// `--tlsv1.2`, `--tlsv1.3`: the oldest version accepted; `--tls-max`: the newest offered.
    public var minimumVersion = SecureVersion.tls1_2
    public var maximumVersion = SecureVersion.tls1_3

    /// The roots macOS keeps in a file, Mozilla's, which its own curl uses. Newer ones, and those an administrator adds to the
    /// keychain, aren't in it: macOS is asked about them.
    static let systemRootFile = [UInt8]("/etc/ssl/cert.pem".utf8)

    /// Whether no roots are named, so that the system's are trusted.
    var usesSystemRoots: Bool { rootFiles.isEmpty && rootDirectories.isEmpty }
    /// Whether macOS is asked about a server the roots read don't vouch for: when told to, and when the system's are trusted. Not then
    /// with revocation lists, which macOS can't be given: it could trust what they revoke.
    package var consultsSystem: Bool { asksSystem || usesSystemRoots && revocationFile == nil }
    /// Whether sessions are kept and gone on with. Not where each connection is to be told anew that the certificate is good (`--cert-status`, as curl has it). Otherwise the
    /// certificates a session was given with are judged again before it's gone on with (``ConnectionContext``).
    var resumesSessions: Bool { keepsSessions && !asksStatus }

    public init() {}
}

/// A version of TLS. (curl's options name the first two, which swurl doesn't have.)
public enum SecureVersion: Int, Sendable, Comparable {
    case tls1_0, tls1_1, tls1_2, tls1_3

    public static func <(a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// The roots, and lists of what's revoked, as they're read from files (``SharedTrust`` keeps them), and what servers' certificates are to them.
package enum TrustedRoots {
    /// What checks certificates by one set of roots, and the chains it has found good: always handed out together, so that no chain counts for other roots.
    package struct Judge {
        let verifier: CertificateVerifier
        package let accepted = AcceptedChains()
    }

    /// More of a file of revocation lists isn't read: a list of a million certificates is 50 to 70 MB of text.
    private static let maximumRevocationByteCount = 1 << 30
    /// Nor of one of certificates or a key, which is parsed whole: the system's file of roots has 350 KB. (curl has no limit.)
    static let maximumCertificateByteCount = 1 << 26

    private static func unusable(_ message: String) -> Connection.CertificateRefusal {
        Connection.CertificateRefusal(reason: TransferError(.caCertificateFile, message), alert: .internalError)
    }

    /// Reads `options`' roots and lists.
    ///
    /// - Parameter files: Reads them, and takes them down, and the folders looked through.
    static func judge(for options: TLSOptions, reading files: inout SourceFiles) throws(Connection.CertificateRefusal) -> Judge {
        // (macOS can't be given lists.)
        if options.revocationFile != nil, options.asksSystem {
            throw Connection.CertificateRefusal(reason: TransferError(.notBuiltIn, "CRL file not supported with native CA store; "
                    + "the platform verifier has no CRL attachment API"), alert: .internalError)
        }
        var store = TrustStore(), lists: RevocationLists?
        if options.revocationFile != nil { lists = RevocationLists() }
        for directory in options.rootDirectories {
            files.willList(directory)
            // (A folder that isn't there has no roots, as curl has it, and neither has a file that's something else.)
            for path in Self.rootFiles(in: directory) {
                guard let contents = files.contents(of: path) else { continue }
                try? store.add(pem: contents)
            }
            for path in lists == nil ? [] : Self.rootFiles(in: directory, areLists: true) {
                // (As with roots: one that's no good isn't there. The lists before it in its file are.)
                do { try Self.load(files.contents(of: path, limit: Self.maximumRevocationByteCount), of: path, into: &lists!) } catch { continue }
            }
        }
        for path in options.usesSystemRoots ? [TLSOptions.systemRootFile] : options.rootFiles {
            let name = String(decoding: path, as: UTF8.self)
            guard let contents = files.contents(of: path) else {
                throw unusable("error adding trust anchors from file: \(name)")
            }
            // (OpenSSL takes both from either file.)
            do {
                try lists?.add(pem: contents.span.bytes)
                try store.add(pem: contents)
            } catch { throw unusable("error adding trust anchors from file: \(name)") }
        }
        guard store.count > 0 || !options.rootDirectories.isEmpty || options.asksSystem else { throw unusable("error adding trust anchors: no certificate found") }
        if let path = options.revocationFile {
            try Self.load(files.contents(of: path, limit: Self.maximumRevocationByteCount), of: path, into: &lists!)
        }
        var verifier = CertificateVerifier(trustStore: store)
        verifier.revocationLists = lists
        verifier.serverKeyUsage = .asOpenSSL
        return Judge(verifier: verifier)
    }

    /// Judges a server's certificates by `judge`'s roots, and macOS's where `options` say so. Several threads may at once.
    ///
    /// A chain those roots vouched for a moment ago isn't checked again (``AcceptedChains``). Only that is remembered: not a refusal, not macOS's word, and nothing
    /// where there are revocation lists. That the server has the certificate's key is TLS's to check, each time; so are its status here, and a pinned key by the caller.
    ///
    /// - Returns: The path to one of the roots; `nil` if it's macOS that trusts the server.
    @discardableResult
    package static func verify(
        _ chain: [[UInt8]], status: [UInt8]?, host: [UInt8], _ options: TLSOptions, by judge: Judge, unixTime time: Int = Int(Timestamp.now.seconds)
    ) throws(Connection.CertificateRefusal) -> VerifiedChain? {
        let verifier = judge.verifier, remembers = verifier.revocationLists == nil, path: VerifiedChain?
        if remembers, let known = judge.accepted.finding(chain, host: host, unixTime: time, now: AcceptedChains.now) { path = known.path } else {
            do {
                let found = try verifier.verify(chain: chain, host: host.span.bytes, unixTime: time)
                if remembers { judge.accepted.insert(chain, host: host, validity: found.validity, path: found, now: AcceptedChains.now) }
                path = found
            } catch {
                // Only a chain that leads to no known root is macOS's to judge.
                let isKnown = switch error {
                case .unableToGetLocalIssuer, .selfSigned, .selfSignedInChain: !options.consultsSystem || !SystemTrust.trusts(chain, host: host)
                default: true
                }
                if isKnown { throw Connection.CertificateRefusal(reason: error.transferError(host: host.span.bytes), alert: error.alert, problem: error) }
                path = nil
            }
        }
        guard options.asksStatus else { return path }
        do throws(Connection.CertificateRefusal) { try verifyStatus(status, chain, verifier) } catch {
            var error = error
            error.path = path
            throw error
        }
        return path
    }

    /// Checks the word a server sent about its certificate. (Where only macOS knows the issuer, none does: it has no path to check it by.)
    static func verifyStatus(_ status: [UInt8]?, _ chain: [[UInt8]], _ verifier: CertificateVerifier) throws(Connection.CertificateRefusal) {
        do { try verifier.verifyStatus(status, chain: chain, unixTime: Int(Timestamp.now.seconds)) } catch {
            throw Connection.CertificateRefusal(reason: TransferError(.badCertificateStatus, error.description), alert: .badCertificateStatusResponse)
        }
    }

    private static func load(_ contents: [UInt8]?, of path: [UInt8], into lists: inout RevocationLists) throws(Connection.CertificateRefusal) {
        do throws(CertificateError) {
            guard let contents, try lists.add(pem: contents.span.bytes) > 0 else { throw .malformedRevocationList }
        } catch {
            throw Connection.CertificateRefusal(
                reason: TransferError(.revocationListFile, "error loading CRL file: \(String(decoding: path, as: UTF8.self))"), alert: .internalError
            )
        }
    }

    /// The files in a folder that OpenSSL would look for: eight hexadecimal digits (a hash of the subject), a dot, and a number; for a
    /// revocation list (a hash of its issuer) with an `r` before the number.
    private static func rootFiles(in directory: [UInt8], areLists: Bool = false) -> [[UInt8]] {
        var paths: [[UInt8]] = []
        try? FileIO.forEachEntry(of: directory) { name in
            let name = [UInt8](copying: name)
            let isHash = name.count > 9 && name[8] == UInt8(ascii: ".") && name[..<8].allSatisfy { $0.isASCIIDigit || UInt8(ascii: "a")...UInt8(ascii: "f") ~= $0 }
            guard isHash, (name[9] == UInt8(ascii: "r")) == areLists else { return true }
            let number = name[(areLists ? 10 : 9)...]
            if !number.isEmpty, number.allSatisfy(\.isASCIIDigit) { paths.append(directory + [UInt8(ascii: "/")] + name) }
            return true
        }
        return paths
    }
}

extension CertificateError {
    /// curl's exit code and words for a server that can't be trusted.
    func transferError(host: RawSpan) -> TransferError {
        let name = String(decoding: host, as: UTF8.self)
        let reason = if case .hostNameMismatch = self {
            "SSL: no alternative certificate subject name matches target hostname '\(name)'"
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
}

extension TLSClientError {
    /// curl's words, near enough: OpenSSL's codes say nothing more.
    func connectError() -> TransferError {
        switch self {
        case .unsupportedServerVersion:
            TransferError(.tlsConnectError, "TLS connect error: the server speaks no version of TLS that was offered (swurl has 1.2 and 1.3)")
        case let .peerAlert(alert): TransferError(.tlsConnectError, "TLS connect error: \(alert.sentence)")
        case .truncated: TransferError(.tlsConnectError, "TLS connect error: unexpected eof while reading")
        case let .failed(failure): TransferError(.tlsConnectError, "TLS connect error: \(failure)")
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
    /// Whether the socket has taken a part of what's in ``outgoing``. The rest goes before anything more is sealed: room would
    /// have to be made for that by moving the rest, each time the socket takes a little.
    var isPartlySent = false
    /// Whether TLS itself keeps sealed bytes for which ``outgoing`` had no room, or has something to say: a batch may end with a record that didn't fit.
    /// (A server that sends no more may still be sent something.)
    var hasSealedMore: Bool { (session.status == .connected || session.status == .peerClosed) && session.hasPendingOutput }
    /// Whether batches may grow (``Connection/growBatch()``): an upload is on its way.
    var isUploading = false
    /// Ciphertext received, ever; and how much is worth waiting for, and with what.
    var receivedByteCount = 0
    var batching = ReceiveBatching()
    var gathering = SocketGathering()

    init(_ configuration: TLSClientConfiguration, receiving: Int, sending: Int) {
        session = TLSClientConnection(configuration)
        encrypted = ByteBuffer(capacity: receiving)
        outgoing = ByteBuffer(capacity: sending)
    }

    /// As `recv`, into ``encrypted``.
    func receive(from descriptor: Int32, _ flags: Int32) -> Int {
        encrypted.ensureRoom(Connection.encryptedCapacity)
        return encrypted.receive(from: descriptor, flags)
    }
}

extension Connection {
    /// How often in a row ciphertext may come without any data in it.
    private static let maximumFruitlessReceiveCount = 1000
    /// The ciphertext asked for at once: a few records. (On an M1 Max, 32 KB takes 4 to 8% more CPU time for a large download, more than
    /// 64 KB no less.)
    static let encryptedCapacity = 64 << 10
    /// Plaintext sealed at once, and the room its records need.
    static let outgoingCapacity = 64 << 10 + 2048
    /// The same for an upload, whose batches begin at 128 KB and grow to 512 KB: a `send` costs less for each byte the more it's given.
    /// (On an M1 Max, 20 MB took 4.9 ms of CPU time in batches of 128 KB, 4.7 in batches of 512 KB and of 1 MB.)
    private static let uploadCapacity = 128 << 10 + 4096
    private static let largestUploadCapacity = 512 << 10 + 16 << 10

    /// Makes room for an upload's first batches; one that fits the usual ones needs none.
    func prepareToSealUpload(of byteCount: Int?) {
        guard let tls, byteCount ?? .max > Self.outgoingCapacity else { return }
        tls.outgoing.reserveCapacity(Self.uploadCapacity)
        tls.isUploading = true
    }

    /// Makes room for larger batches, after the socket took a full one whole. One that doesn't keep up gets no more at once than
    /// it did: that would only be sealed long before it's sent, and called uploaded.
    private func growBatch() {
        guard let tls, tls.outgoing.capacity < Self.largestUploadCapacity else { return }
        tls.outgoing.reserveCapacity(Swift.min(tls.outgoing.capacity &* 4, Self.largestUploadCapacity))
    }

    /// Lets go of an upload's room: a connection may be kept for long.
    func finishSealingUpload() {
        guard let tls, tls.isUploading else { return }
        tls.isUploading = false
        if tls.outgoing.isEmpty { tls.outgoing = ByteBuffer(capacity: 0) }
    }

    /// Asks for tickets, and offers one if there's any for where this connection leads.
    func prepareToResume(_ configuration: inout TLSClientConfiguration, _ options: TLSOptions, _ context: ConnectionContext) {
        guard options.resumesSessions, var keeper = context.keeper(for: route) else { return }
        keeper.identity = configuration.identity?.certificateChain ?? []
        configuration.requestsTickets = true
        offeredSession = context.offer(for: route, in: &configuration)
        sessionKeeper = keeper
    }

    /// Whether its session is an earlier connection's.
    var isResumed: Bool {
        if let http3 { return http3.session.quic.isResumed }
        return tls?.session.isResumed ?? false
    }

    /// The certificates the server sent, or had sent when the session began that this one goes on with.
    var serverChain: [[UInt8]] {
        if let http3 { return http3.session.quic.certificateChain }
        return tls?.session.certificateChain ?? []
    }

    /// The TLS handshake.
    ///
    /// - Parameter verify: Judges the server's certificates: throws the reason to go no further. (Not asked in a resumed one.)
    func secure(
        _ configuration: TLSClientConfiguration, until deadline: Deadline, verify: ([[UInt8]]) throws(CertificateRefusal) -> Void
    ) throws(TransferError) {
        startSecuring(configuration)
        try finishSecuring(until: deadline, verify: verify)
    }

    private func startSecuring(_ configuration: TLSClientConfiguration) {
        tls = SecureState(configuration, receiving: Self.encryptedCapacity, sending: Self.outgoingCapacity)
        received.reserveCapacity(Self.encryptedCapacity)
    }

    /// Leaves the handshake until there's a request to go along with it, if the session offered allows that.
    func startDeferred(_ configuration: TLSClientConfiguration) -> Bool {
        startSecuring(configuration)
        isDeferred = tls!.session.earlyDataCapacity > 0
        if !isDeferred { tls = nil }
        return isDeferred
    }

    /// After a handshake whose early data the server took: sends this side's end of it, for nothing else is coming to take it along, and sees to what of the answer
    /// came with the server's.
    func finishEarlyData(until deadline: Deadline) {
        // (A server that has answered already may be gone. If the answer isn't there, receiving says what's wrong.)
        do { try flushSecure(until: deadline) } catch { tls!.outgoing.consume(tls!.outgoing.unreadByteCount) }
        hasEarlyAnswer = !received.isEmpty
    }

    /// The rest of the handshake, or all of it.
    func finishSecuring(until deadline: Deadline, verify: ([[UInt8]]) throws(CertificateRefusal) -> Void) throws(TransferError) {
        // (To early data a server may have answered and said goodbye before this side is done.)
        while tls!.session.status != .connected, tls!.session.status != .peerClosed || !tls!.session.isEarlyDataAccepted {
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
                case let .tls(failure):
                    securingFailure = failure
                    throw failure.connectError()
                case .timedOut: throw TransferError(.timedOut, "SSL connection timeout")
                case let .system(code), let .source(code):
                    throw TransferError(.tlsConnectError, "TLS connect error: \(code == 0 ? "unexpected eof while reading" : String(systemError: code))", systemError: code)
                }
            }
        }
        // (Not after a handshake that failed, or was given up: it may have taken no time at all.)
        if let witness {
            witness.judge()
            self.witness = nil
        }
        // The client's last message stays for the request to take along.
    }

    /// Why a chain wasn't accepted, for the user and for the server.
    package struct CertificateRefusal: Error {
        package var reason: TransferError
        var alert: TLSAlert
        /// What's wrong with the chain; `nil` if it's something else, such as its status, or the roots. And the path it was found good by before that.
        var problem: CertificateError?, path: VerifiedChain?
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
    var isHTTP2: Bool { (isDeferred ? tls?.session.earlyApplicationProtocol : tls?.session.applicationProtocol) == [0x68, 0x32] }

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
        if let sessionKeeper, tls!.session.hasTickets { sessionKeeper.keepTickets(&tls!.session) }
        return received.unreadByteCount &- before
    }

    static func open(_ session: inout TLSClientConnection, _ encrypted: borrowing ByteBuffer, into buffer: inout ByteBuffer) throws(TLSClientError) -> TransformProgress {
        buffer.ensureRoom(encryptedCapacity)
        return try buffer.fill { output throws(TLSClientError) in try session.receive(encrypted.unread, into: &output) }
    }

    /// Whether a record has come whole and waits to be opened (there was no room for it): the socket says nothing of it.
    var hasWholeRecord: Bool {
        guard tls != nil || proxyTLS != nil else { return false }
        return tls.map { Self.hasWholeRecord($0.encrypted) } ?? false || proxyTLS.map { Self.hasWholeRecord($0.encrypted) } ?? false
    }

    static func hasWholeRecord(_ encrypted: borrowing ByteBuffer) -> Bool {
        encrypted.unreadByteCount >= 5 && encrypted.unreadByteCount >= 5 &+ Int(recordByteCount(encrypted))
    }

    /// The length in the header at the buffer's start.
    private static func recordByteCount(_ encrypted: borrowing ByteBuffer) -> UInt16 {
        UInt16(encrypted.unread.byte(at: 3)) << 8 | UInt16(encrypted.unread.byte(at: 4))
    }

    /// As `receive(until:)`, through TLS.
    func receiveSecure(until deadline: Deadline) throws(SocketFailure) -> Int {
        if hasEarlyAnswer {
            hasEarlyAnswer = false
            return received.unreadByteCount
        }
        var fruitless = 0
        while true {
            let count = try openRecords()
            if count > 0 { return count }
            if tls!.session.status == .peerClosed { return 0 }
            // Records that carry nothing (tickets, key updates, empty ones) are few in an honest connection.
            fruitless += 1
            guard fruitless < Self.maximumFruitlessReceiveCount else { throw .tls(.failed(TLSFailure(.unexpectedMessage))) }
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
        if let proxyTLS { return sendThroughProxy(proxyTLS) }
        let count = Self.send(state.outgoing, to: descriptor, sendFlags)
        if count > 0 { sentByteCount &+= count }
        return count
    }

    static func send(_ buffer: borrowing ByteBuffer, to descriptor: Int32, _ flags: Int32 = 0) -> Int {
        // Unsafe: `send` reads the buffer's unread bytes. Safe: it's given their count.
        buffer.unread.withUnsafeBytes { unsafe Darwin.send(descriptor, $0.baseAddress, $0.count, MSG_NOSIGNAL | flags) }
    }

    private func sendSealed(until deadline: Deadline) throws(SocketFailure) {
        while hasUnsent {
            if tls!.outgoing.isEmpty { try seal(RawSpan(), RawSpan()) }
            let count = sendSealedOnce()
            if count >= 0 {
                tls!.outgoing.consume(count)
                tls!.isPartlySent = !tls!.outgoing.isEmpty
                continue
            }
            switch errno {
            case EINTR: continue
            case EAGAIN: try waitForRoom(until: deadline)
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

    static func seal(_ session: inout TLSClientConnection, _ head: RawSpan, _ body: RawSpan, into buffer: inout ByteBuffer) throws(TLSClientError) -> Int {
        // (Nothing to say, and nowhere to say it: most often it's asked for what may be waiting.)
        if buffer.capacity == 0, head.byteCount == 0, body.byteCount == 0, !session.hasPendingOutput { return 0 }
        buffer.ensureRoom(outgoingCapacity)
        return try buffer.fill { output throws(TLSClientError) in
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
        if tls!.isPartlySent || tls!.outgoing.availableCapacity < Self.leastSealingRoom { guard pushSealed() else { return -1 } }
        return try seal(head, body)
    }

    /// A record of the largest size, and a head's.
    private static let leastSealingRoom = 18 << 10

    /// What there is, opened, without waiting: 0 at the end or on a failure, -1 when nothing has come.
    func receiveSecurelyNow() -> Int {
        var fruitless = 0
        while true {
            let count = receiveEncryptedAvailable(MSG_DONTWAIT)
            guard count > 0 else { return count == 0 || errno != EAGAIN ? 0 : -1 }
            guard let opened = try? openRecords(), tls!.session.status == .connected else { return 0 }
            if opened > 0 { return opened }
            // (As when it waits: more tickets than that are no honest server's.)
            fruitless &+= 1
            guard fruitless < Self.maximumFruitlessReceiveCount else { return 0 }
        }
    }

    /// Sealed bytes the socket hasn't taken.
    var hasUnsent: Bool { (tls.map { !$0.outgoing.isEmpty || $0.hasSealedMore } ?? false) || isProxyWaiting || http3Tunnel?.hasUnsent ?? false }

    /// Gives the socket what's sealed.
    ///
    /// - Returns: Whether it took all of it; if not, `errno` says why.
    func pushSealed() -> Bool {
        guard let tls else {
            guard let tunnel, let proxyTLS else { return true }
            return pushTunnel(tunnel, proxyTLS)
        }
        while true {
            if tls.outgoing.isEmpty {
                guard tls.hasSealedMore else { break }
                // (It fails for keys at their limit only, which a connection's own never are.)
                guard (try? Self.seal(&tls.session, RawSpan(), RawSpan(), into: &tls.outgoing)) != nil, !tls.outgoing.isEmpty else {
                    errno = EBADMSG
                    return false
                }
            }
            let isFull = !tls.isPartlySent && tls.outgoing.availableCapacity < Self.leastSealingRoom
            let count = sendSealedOnce()
            guard count >= 0 else { return false }
            tls.outgoing.consume(count)
            tls.isPartlySent = !tls.outgoing.isEmpty
            if tls.isUploading, isFull, !tls.isPartlySent { growBatch() }
        }
        guard let proxyTLS else { return true }
        return tunnel.map { pushTunnel($0, proxyTLS) } ?? push(proxyTLS)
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
