public import Bytes
public import BytesCrypto

// A TLS 1.3 client connection over a byte stream, without I/O: `TLSClientHandshake`'s messages in records (RFC 8446, 5),
// then application data through `TLSRecordOpener` and `TLSRecordSealer`. After the handshake nothing allocates: a record
// is opened from the receive buffer into the caller's output and sealed from the caller's bytes into it, decrypted and
// encrypted in place there. TLS 1.2's records, for a server that chooses that version, are `TLS12ClientConnection.swift`'s.

/// A TLS client connection, 1.3 or 1.2: bytes from the peer in, bytes for it out, application data both ways.
///
/// ```swift
/// var tls = TLSClientConnection(TLSClientConfiguration(serverName: "example.com", applicationProtocols: [http11]))
/// while tls.status != .connected {
///     try tls.write(into: &output); send(output)                       // ClientHello, a second one, or an alert
///     let progress = try tls.receive(buffer, into: &plaintext)         // Keep the bytes it didn't consume
///     if tls.status == .certificateDecision {
///         guard isTrusted(tls.certificateChain) else { tls.rejectCertificate(.unknownCA); … }  // write once more, close
///         try tls.acceptCertificate()                                  // Then receive again, with what's left
///     }
/// }
/// try tls.write(request, into: &output); send(output)                  // Finished and the request, in one send
/// ```
///
/// After an error, ``write(_:into:)`` still gives the alert for the peer.
public struct TLSClientConnection: ~Copyable, Sendable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    /// Where the connection is.
    public enum Status: Sendable {
        /// Handshaking: write what's pending, then receive.
        case handshaking
        /// The caller's answer about ``TLSClientConnection/certificateChain`` is needed; nothing more is received until then.
        case certificateDecision
        /// Application data flows. (Finished may still be pending: the next write sends it first.)
        case connected
        /// The peer sent `close_notify`: no more data comes; writing still works.
        case peerClosed
        /// It failed: only a pending alert is left to write.
        case failed
    }

    // (In this order they take the least room: those aligned to 16 bytes first, and the small ones where one of those ends.)
    var opener: TLSRecordOpener?
    /// Whether the compatibility mode's change_cipher_spec was sent (RFC 8446, D.4): once.
    var sentChangeCipherSpec = false
    /// A KeyUpdate answering the peer's waits to be written: one answers any number of requests (RFC 8446, 4.6.3).
    var keyUpdatePending = false
    var failure: TLSClientError?
    var isPeerClosed = false
    var isWriteClosed = false
    var sealer: TLSRecordSealer?
    /// Room for one handshake record's plaintext, while there's a handshake.
    var scratch: [UInt8] = []
    /// What protects the handshake's records: nothing any more once it's over.
    var handshakeRecords = HeapBlock(TLSHandshakeRecords())
    /// TLS 1.2's records, if the server chose that version, from this side's ChangeCipherSpec on.
    var records12 = HeapBlock<TLS12Records>()
    /// The warnings a server sent during the handshake: TLS 1.2's, and user_canceled.
    var warningCount = 0
    var handshake: TLSClientHandshake
    /// Records of the handshake not written yet, from `pendingOffset`.
    var pending: [UInt8] = []
    var pendingOffset = 0
    /// The change_cipher_specs received and dropped.
    var ignoredRecordCount = 0
    var sentEarlyDataByteCount = 0
    /// The records a key may protect; the suite's own limit unless testing.
    var recordLimit: UInt64?
    /// (The last: after everything that has keys.)
    private let eraser = DeadStackEraser()

    /// Starts a connection: its ClientHello is ready to be written.
    ///
    /// - Parameter configuration: What to ask for, without QUIC's transport parameters.
    public init(_ configuration: TLSClientConfiguration) {
        self.init(TLSClientHandshake(configuration))
    }

    /// A connection over a handshake just made: for tests.
    package init(_ handshake: consuming TLSClientHandshake, recordLimit: UInt64? = nil) {
        precondition(handshake.configuration.quicTransportParameters == nil, "QUIC has no TLS records")
        self.handshake = handshake
        self.recordLimit = recordLimit
        queueHello()
    }

    // MARK: - What a driver sees

    /// Where the connection is.
    public var status: Status {
        if failure != nil { return .failed }
        if isPeerClosed { return .peerClosed }
        return switch handshake.status {
        case .negotiating: .handshaking
        case .certificateDecision: .certificateDecision
        case .complete: .connected
        case .failed: .failed
        }
    }

    /// The server's certificates, DER, its own first, as it sent them, also after the handshake and after a refusal: ``TLSClientHandshake/certificateChain``.
    public var certificateChain: [[UInt8]] { handshake.certificateChain }
    /// The OCSP response the server sent with its certificate, DER, or nil: ``TLSClientHandshake/certificateStatus``.
    public var certificateStatus: [UInt8]? { handshake.certificateStatus }
    /// The application protocol the server chose, or nil.
    public var applicationProtocol: [UInt8]? { handshake.applicationProtocol }
    /// The version, once the server has chosen it.
    public var version: TLSVersion? { handshake.version }
    /// TLS 1.3's cipher suite, once the server has chosen it.
    public var cipherSuite: TLSCipherSuite? { handshake.cipherSuite }
    /// TLS 1.2's, if the server chose that version.
    public var tls12CipherSuite: TLS12CipherSuite? { handshake.tls12CipherSuite }
    /// The traffic secret protecting what `sender` sends at `level`, as ``TLSClientHandshake/secret(_:_:)``. (A key log has its own way:
    /// ``TLSClientConfiguration/keyLog``.) Nil once the
    /// connection has its keys, unless ``TLSClientConfiguration/keepsTrafficSecrets`` is set; then the application level's stay the first ones after a KeyUpdate.
    public func secret(_ level: TLSEncryptionLevel, _ sender: TLSSender) -> TLSSecret? { handshake.secret(level, sender) }
    /// The ClientHello's random: how a key log names the connection.
    public var clientRandom: InlineArray<32, UInt8> { handshake.clientRandom }
    /// Whether data flows, in TLS 1.2.
    var isConnected12: Bool { records12.isEmpty ? false : records12.value.opener != nil }
    /// Whether ``write(_:into:)`` has something to write without being given any data.
    public var hasPendingOutput: Bool { pendingOffset < pending.count ? true : sealer.hasSealedRecords }
    /// The room ``receive(_:into:)`` needs in its output to open any record, and so to be sure to make progress.
    public static var minimumOutputCapacity: Int { TLSRecordOpener.minimumOutputCapacity }
    /// The input that surely holds a whole record.
    public static var maximumRecordByteCount: Int { TLSRecordOpener.maximumUnitByteCount }

    /// Trusts ``certificateChain``. The handshake goes on, often to its end: then receive again, first with the bytes the
    /// last call left.
    ///
    /// - Throws: `TLSClientError` if what had arrived after the certificate is wrong.
    /// - Precondition: ``status`` is `.certificateDecision`.
    public mutating func acceptCertificate() throws(TLSClientError) {
        // It may have ended while the certificate was looked at.
        if let failure { throw failure }
        try erasingDeadStack(depth: handshakeStackDepth) { () throws(TLSClientError) in
            do throws(TLSClientError) {
                try handshake.acceptCertificate()
                try advance()
            } catch {
                throw fail(error)
            }
        }
    }

    /// Refuses ``certificateChain``: the connection fails, with an alert to write.
    ///
    /// - Parameter alert: Why, for the server.
    /// - Precondition: ``status`` is `.certificateDecision`.
    public mutating func rejectCertificate(_ alert: TLSAlert) {
        guard failure == nil else { return }
        erasingDeadStack(depth: handshakeStackDepth) {
            handshake.rejectCertificate(alert)
            _ = fail(.failed(TLSFailure(alert, .certificateRefused)))
        }
    }

    // MARK: - Receiving

    /// Takes the next bytes from the peer: whole records are handled, their application data appended to `output`.
    ///
    /// - Parameters:
    ///   - input: The bytes received and not consumed yet.
    ///   - output: Where application data goes.
    /// - Returns: What was consumed and produced, and `.needsInput` (receive more, or write, or answer about the
    ///   certificate: see ``status``), `.needsOutput` (no room for the next record), or `.finished` after the peer's
    ///   `close_notify`.
    /// - Throws: `TLSClientError`, for good. What `output` got before is the peer's, authenticated.
    public mutating func receive(_ input: RawSpan, into output: inout OutputRawSpan) throws(TLSClientError) -> TransformProgress {
        if let failure { throw failure }
        guard opener == nil else { return try receiveData(input, into: &output) }
        guard !isConnected12 else { return try receiveData12(input, into: &output) }
        do throws(TLSClientError) {
            let consumed = try erasingDeadStack(depth: handshakeStackDepth) { () throws(TLSClientError) in try receiveHandshakeRecords(input) }
            let rest = input.extracting(droppingFirst: consumed)
            guard opener != nil || isConnected12 else { return TransformProgress(consumed: consumed, produced: 0, status: .needsInput) }
            let progress = try opener != nil ? receiveData(rest, into: &output) : receiveData12(rest, into: &output)
            return TransformProgress(consumed: consumed &+ progress.consumed, produced: progress.produced, status: progress.status)
        } catch {
            throw fail(error)
        }
    }

    /// Handles the whole records of the handshake at the start of `input`, and returns how many bytes that was.
    private mutating func receiveHandshakeRecords(_ input: RawSpan) throws(TLSClientError) -> Int {
        var consumed = 0
        while handshake.status == .negotiating, let count = try receiveHandshakeRecord(input.extracting(droppingFirst: consumed)) {
            consumed &+= count
        }
        return consumed
    }

    /// The transport has ended.
    ///
    /// - Throws: ``TLSClientError/truncated`` unless the peer said it was done (`close_notify`): then what was received
    ///   may be cut short, by an attacker too (RFC 8446, 6.1); or the error the connection already failed with.
    public mutating func receiveEnd() throws(TLSClientError) {
        if let failure { throw failure }
        guard isPeerClosed else { throw fail(.truncated) }
    }

    /// Handles the handshake record at the start of `input` and returns its length, or nil if it isn't all there.
    private mutating func receiveHandshakeRecord(_ input: RawSpan) throws(TLSClientError) -> Int? {
        guard handshake.version != .tls1_2 else {
            let size = try receiveHandshakeRecord12(input)
            if size != nil { try advance12() }
            return size
        }
        // Judged by its first byte, then its length, before the rest is waited for: a plain HTTP server's answer fails
        // at once.
        let start: TLSRecordHeader?
        do throws(TLSAlert) { start = try TLSRecordHeader(input) } catch { throw .failed(TLSFailure(error, handshake.version == nil ? .notTLS : nil)) }
        guard let header = start else { return nil }
        let type = header.type, length = header.byteCount
        let isProtected = type == .applicationData
        guard length <= (isProtected ? TLSRecord.maximumPlaintext &+ 256 : TLSRecord.maximumPlaintext) else { throw .failed(.recordOverflow) }
        guard isProtected == (handshakeRecords.value.opener.value != nil) || type == .changeCipherSpec else { throw .failed(.unexpectedMessage) }
        let size = header.recordByteCount
        guard input.byteCount >= size else { return nil }
        let body = input.extracting(5..<size)
        // RFC 8446, 5.1: nothing comes between a handshake message's parts.
        switch type {
        case .changeCipherSpec:
            // Dropped, for middleboxes' sake, exactly as RFC 8446, 5 has it: one byte, 1, until the peer's Finished.
            guard length == 1, body.byte(at: 0) == 1, !handshake.hasPartialMessage else { throw .failed(.unexpectedMessage) }
            // One is what a server sends (two with a second ClientHello): without a limit it could send them for ever.
            ignoredRecordCount &+= 1
            guard ignoredRecordCount <= 8 else { throw .failed(.unexpectedMessage) }
        case .applicationData:
            try receiveProtected(header: input.extracting(first: 5), body: body)
        case .handshake, .alert:
            try receiveContent(type, body)
        }
        try advance()
        return size
    }

    /// Opens a protected handshake record.
    private mutating func receiveProtected(header: RawSpan, body: RawSpan) throws(TLSClientError) {
        if scratch.isEmpty { scratch = [UInt8](repeating: 0, count: TLSRecord.maximumPlaintext &+ 256) }
        // Out of `self` while its messages are handled.
        var scratch: [UInt8] = []
        swap(&scratch, &self.scratch)
        defer { swap(&scratch, &self.scratch) }
        let opened: (type: TLSContentType, count: Int)
        do throws(TLSAlert) {
            var raw = scratch.mutableBytes
            guard let result = try handshakeRecords.value.opener.value?.open(header: header, body: body, into: &raw) else { throw .internalError }
            opened = result
        } catch {
            throw .failed(TLSFailure(error))
        }
        // Application data can't come before the server's Finished (it sends none early to a client it hasn't resumed).
        guard opened.type != .applicationData else { throw .failed(.unexpectedMessage) }
        try receiveContent(opened.type, scratch.span.bytes.extracting(first: opened.count))
    }

    /// Handles a handshake or alert record's content.
    private mutating func receiveContent(_ type: TLSContentType, _ content: RawSpan) throws(TLSClientError) {
        guard type == .handshake else {
            guard !handshake.hasPartialMessage else { throw .failed(.unexpectedMessage) }
            guard content.byteCount == 2 else { throw .failed(.decodeError) }
            guard let alert = TLSAlert(rawValue: content.byte(at: 1)) else { throw .failed(.illegalParameter) }
            // Before the server has chosen a version, a warning may be an older one's, which needn't end anything: that
            // it doesn't know the name asked for.
            if alert == .unrecognizedName, content.byte(at: 0) == 1, handshake.version == nil, handshake.configuration.offersTLS12 {
                return try countWarning()
            }
            // RFC 8446, 6.1: close_notify follows, and that's the end, as from ``TLSRecordOpener`` later.
            if alert == .userCanceled { return try countWarning() }
            // A server without any version offered says so with this one, unprotected.
            throw alert == .protocolVersion && handshakeRecords.value.opener.value == nil ? .unsupportedServerVersion : .peerAlert(alert)
        }
        // RFC 8446, 5.1: no empty handshake records.
        guard !content.isEmpty else { throw .failed(.unexpectedMessage) }
        try handshake.receive(content, at: handshakeRecords.value.opener.value == nil ? .initial : .handshake)
    }

    /// Takes what the handshake has produced: a second ClientHello, keys, the last flight.
    private mutating func advance() throws(TLSClientError) {
        guard handshake.version != .tls1_2 else {
            // RFC 8446, D.3: a server that has forgotten TLS 1.3 since it gave the ticket can't read what follows the ClientHello.
            guard sentEarlyDataByteCount == 0 else { throw .unsupportedServerVersion }
            return try advance12()
        }
        if handshakeRecords.value.opener.value == nil, let secret = handshake.secret(.handshake, .server) { handshakeRecords.value.opener.value = TLSRecordProtection(secret: secret) }
        queueHello()
        guard handshake.status == .complete, let handshakeSecret = handshake.secret(.handshake, .client),
              let reading = handshake.secret(.application, .server), let writing = handshake.secret(.application, .client) else { return }
        queueChangeCipherSpec()
        endEarlyData()
        let flight = handshake.takeOutput(at: .handshake)
        var protection = TLSRecordProtection(secret: handshakeSecret)
        // A client's certificates can take more than a record.
        var offset = 0
        while offset < flight.count {
            let end = min(offset &+ TLSRecord.maximumPlaintext, flight.count)
            Self.seal(flight.span.bytes.extracting(offset..<end), .handshake, &protection, into: &pending)
            offset = end
        }
        opener = TLSRecordOpener(secret: reading)
        opener?.keepsTickets = handshake.requestsTickets
        sealer = TLSRecordSealer(secret: writing, recordLimit: recordLimit)
        protection.clear()
        handshakeRecords.release()
        handshake.forgetSecrets()
        scratch = []
    }

    /// Opens application records into `output`, and answers a KeyUpdate that asks for one.
    private mutating func receiveData(_ input: RawSpan, into output: inout OutputRawSpan) throws(TLSClientError) -> TransformProgress {
        let progress: TransformProgress
        do throws(BytesError) {
            // (Never nil here: `receive` checked.)
            progress = try opener!.transform(input, into: &output, flush: .none)
            if opener!.takePeerKeyUpdateRequest() { try answerKeyUpdate() }
            if progress.status == .finished { isPeerClosed = true }
        } catch {
            throw fail(opener.failure)
        }
        if opener.hasTickets { try receiveTickets() }
        return progress
    }

    /// Queues a KeyUpdate, unless one is waiting to be written already: it answers every request before it.
    private mutating func answerKeyUpdate() throws(BytesError) {
        guard !isWriteClosed, !keyUpdatePending else { return }
        do throws(TLSAlert) { try sealer?.updateKeys() } catch { throw .invalidValue }
        keyUpdatePending = true
    }

    // MARK: - Sending

    /// Writes what's pending (handshake records, alerts, KeyUpdates), then `plaintext` as records, each full or ending
    /// with `plaintext`.
    ///
    /// - Parameters:
    ///   - plaintext: Application data. None of it is consumed until ``status`` is `.connected`, nor after ``close()``.
    ///   - output: Where the bytes for the peer go.
    /// - Returns: How much of `plaintext` was consumed and how many bytes were appended; `.needsOutput` if there's more to
    ///   write than there was room, else `.needsInput`.
    /// - Throws: `TLSClientError` if a record can't be sealed.
    @discardableResult
    public mutating func write(_ plaintext: RawSpan = RawSpan(), into output: inout OutputRawSpan) throws(TLSClientError) -> TransformProgress {
        var produced = 0
        if pendingOffset < pending.count {
            produced = deliverPending(into: &output)
            guard pendingOffset == pending.count else { return TransformProgress(consumed: 0, produced: produced, status: .needsOutput) }
        }
        guard sealer != nil || isConnected12 else { return TransformProgress(consumed: 0, produced: produced, status: .needsInput) }
        let data = failure == nil && !isWriteClosed ? plaintext : RawSpan()
        guard sealer != nil else {
            let progress = try writeData12(data, into: &output)
            return TransformProgress(consumed: progress.consumed, produced: produced &+ progress.produced, status: progress.status)
        }
        do throws(BytesError) {
            let progress = try sealer!.transform(data, into: &output, flush: .flush)
            if !sealer.hasSealedRecords { keyUpdatePending = false }
            return TransformProgress(consumed: progress.consumed, produced: produced &+ progress.produced, status: progress.status)
        } catch {
            throw fail(.failed(.internalError)) // Only a key at its limit that can't be updated: never with a secret.
        }
    }

    /// Frees the buffers nothing waits in, for a connection that may be idle for long. They come back when they're needed, which is when there's too little room for a
    /// record that has to be written. (What was in them isn't cleared: the stream's bytes, and records. No keys.)
    public mutating func releaseMemory() {
        sealer?.releaseMemory()
        if pendingOffset == pending.count, pending.capacity > 0 { (pending, pendingOffset) = ([], 0) }
    }

    /// Appends as much of what's pending as `output` has room for, and returns how much.
    mutating func deliverPending(into output: inout OutputRawSpan) -> Int {
        let count = min(pending.count &- pendingOffset, output.freeCapacity)
        output.append(copying: pending.span.bytes.extracting(pendingOffset..<(pendingOffset &+ count)))
        pendingOffset &+= count
        if pendingOffset == pending.count {
            // Kept where data may come this way again (TLS 1.2's, when there's little room).
            pending.removeAll(keepingCapacity: isConnected12)
            pendingOffset = 0
        }
        return count
    }

    /// Says that no more data follows: a `close_notify` to write. The peer may go on sending; but closing before the
    /// handshake is done ends the connection (``status`` is `.failed`, with `user_canceled` its error).
    public mutating func close() {
        guard failure == nil, !isWriteClosed else { return }
        isWriteClosed = true
        erasingDeadStack(depth: handshakeStackDepth) {
            queueAlert(.closeNotify)
            // Nothing more may be sealed after it under the handshake's key, whose first record it was.
            if sealer == nil, !isConnected12 {
                failure = .failed(.userCanceled)
                forgetKeys()
            }
        }
    }

    /// Expects the application record numbered `sequence` next: to open the same records again, in a benchmark.
    package mutating func replay(from sequence: UInt64) {
        opener?.reset(sequence: sequence)
        if isConnected12 { records12.value.opener?.reset(sequence: sequence) }
    }

    // MARK: - Records of this side's handshake

    /// Queues a ClientHello, unprotected; a second one after the change_cipher_spec (RFC 8446, D.4).
    private mutating func queueHello() {
        let hello = handshake.takeOutput(at: .initial)
        guard !hello.isEmpty else { return }
        let isFirst = handshake.retrySuite == nil
        if !isFirst { queueChangeCipherSpec() }
        // RFC 8446, 5.1: the first may say TLS 1.0, for old middleboxes; everything else says 1.2.
        queuePlain(messages: hello.span.bytes, minorVersion: isFirst ? 1 : 3)
    }

    /// Queues handshake messages, unprotected, in as many records as they need.
    mutating func queuePlain(messages: RawSpan, minorVersion: UInt8 = 3) {
        var offset = 0
        while offset < messages.byteCount {
            let end = min(offset &+ TLSRecord.maximumPlaintext, messages.byteCount)
            queuePlain(.handshake, messages.extracting(offset..<end), minorVersion: minorVersion)
            offset = end
        }
    }

    mutating func queueChangeCipherSpec() {
        guard !sentChangeCipherSpec, !handshake.sessionID.isEmpty else { return }
        sentChangeCipherSpec = true
        let one: InlineArray<1, UInt8> = [1]
        queuePlain(.changeCipherSpec, one.span.bytes)
    }

    mutating func queuePlain(_ type: TLSContentType, _ content: RawSpan, minorVersion: UInt8 = 3) {
        let header = TLSRecordHeader(type, byteCount: content.byteCount, version: 0x0300 | UInt16(minorVersion))
        pending.append(copying: header.bytes.span.bytes)
        pending.append(copying: content)
    }

    static func seal(_ content: RawSpan, _ type: TLSContentType, _ protection: inout TLSRecordProtection, into pending: inout [UInt8]) {
        let start = pending.count
        pending.append(contentsOf: repeatElement(0, count: TLSRecord.size(content: content.byteCount)))
        var raw = pending.mutableBytes
        var room = raw._mutatingExtracting(droppingFirst: start)
        // Can't fail: a new key, and no more than a record's size.
        _ = try? protection.seal(content, type: type, into: &room)
    }

    /// Queues an alert under the keys this side writes with now.
    mutating func queueAlert(_ alert: TLSAlert) {
        guard sealer == nil else {
            sealer?.send(alert)
            return
        }
        let message: InlineArray<2, UInt8> = [alert.isFatal ? 2 : 1, alert.rawValue]
        if !records12.isEmpty {
            try? queueSealed12(message.span.bytes, .alert) // Fails only at the key's limit: then without it.
        } else if let secret = handshake.secret(.handshake, .client) {
            var protection = TLSRecordProtection(secret: secret)
            Self.seal(message.span.bytes, .alert, &protection, into: &pending)
            protection.clear()
        } else {
            queuePlain(.alert, message.span.bytes)
        }
    }

    /// Ends the connection with `error`, once, its alert queued; returns the error it ended with.
    mutating func fail(_ error: TLSClientError) -> TLSClientError {
        if let failure { return failure }
        failure = error
        // (Sealing the alert copies the key.)
        erasingDeadStack {
            if let alert = error.alertToSend, !isWriteClosed { queueAlert(alert) }
        }
        // (Not before: the alert is sealed with one of them.)
        forgetKeys()
        // Nothing more is opened. (What seals has the alert, until it's written.)
        opener = nil
        return error
    }

    /// Clears what a handshake that's come to nothing leaves.
    private mutating func forgetKeys() {
        handshake.abandon()
        handshakeRecords.release()
        records12.release()
    }
}

// Reads of an optional noncopyable value: optional chaining would consume it, a `switch` over `self` borrows.

private extension TLSRecordOpener? {
    var hasTickets: Bool {
        switch self {
        case let .some(opener): opener.hasTickets
        case .none: false
        }
    }

    /// The alert it failed with, as this connection's error: the peer's, or the one to send.
    var failure: TLSClientError {
        switch self {
        case let .some(opener):
            let alert = opener.alert ?? .internalError
            return opener.receivedAlert ? .peerAlert(alert) : .failed(TLSFailure(alert))
        case .none:
            return .failed(.internalError)
        }
    }
}

private extension TLSRecordSealer? {
    var hasSealedRecords: Bool {
        switch self {
        case let .some(sealer): sealer.hasSealedRecords
        case .none: false
        }
    }
}
