public import Bytes
internal import Dispatch

// TLS 1.3's record layer (RFC 8446, 5): records protected with the suite's AEAD, as pipeline stages. The sealer
// writes application data (and alerts and KeyUpdates); the opener reads application data and acts on the rest:
// close_notify ends the stream, other alerts and malformed records throw (with the alert to report in
// `alert`), and a peer's KeyUpdate updates its keys.

/// Record framing shared by the sealer and opener.
package enum TLSRecord {
    /// The header: type, legacy version 0x0303, length.
    static var headerSize: Int { 5 }
    /// The AEAD tag.
    static var tagSize: Int { 16 }
    /// The most plaintext per record: 2¹⁴.
    package static var maximumPlaintext: Int { 1 << 14 }
    /// The most a record's protected part may be: plaintext, content type, padding, tag (2¹⁴ + 256).
    static var maximumEncrypted: Int { maximumPlaintext &+ 256 }

    /// A record's size for `count` bytes of content and `padding` zeros: header, content, type, padding, tag.
    package static func size(content count: Int, padding: Int = 0) -> Int { headerSize &+ count &+ 1 &+ padding &+ tagSize }

    /// The per-record nonce: the IV XOR the 64-bit sequence number, big-endian, in its last 8 bytes.
    static func nonce(_ iv: InlineArray<12, UInt8>, sequence: UInt64) -> InlineArray<12, UInt8> {
        perMessageNonce(iv, sequence: sequence)
    }

    /// The KeyUpdate message (RFC 8446, 4.6.3): type 24, length 1, `update_not_requested` (0) or
    /// `update_requested` (1).
    static func keyUpdate(requested: Bool) -> InlineArray<5, UInt8> { [24, 0, 0, 1, requested ? 1 : 0] }
}

/// A record's header (RFC 8446, 5.1, and RFC 5246, 6.2.1): what follows is of `type`, `byteCount` bytes long. TLS 1.2 and 1.3 have the same one.
package struct TLSRecordHeader: Sendable {
    package let type: TLSContentType
    /// The version it says: 0x0303, but for a first ClientHello's. TLS 1.3 ignores it.
    package let version: UInt16
    /// The body's length, unchecked: the most depends on the protection.
    package let byteCount: Int
    /// The whole record's.
    package var recordByteCount: Int { TLSRecord.headerSize &+ byteCount }

    /// A header to write.
    @inline(__always)
    package init(_ type: TLSContentType, byteCount: Int, version: UInt16 = 0x0303) {
        self.type = type
        self.version = version
        self.byteCount = byteCount
    }

    /// The header at the start of `input`, or nil if it isn't all there. A type that isn't one is refused from its first byte: a plain HTTP server's
    /// answer fails at once.
    @inline(__always)
    package init?(_ input: RawSpan) throws(TLSAlert) {
        guard !input.isEmpty else { return nil }
        guard let type = TLSContentType(rawValue: input.byte(at: 0)) else { throw .unexpectedMessage }
        guard input.byteCount >= TLSRecord.headerSize else { return nil }
        self.type = type
        version = UInt16(input.byte(at: 1)) &<< 8 | UInt16(input.byte(at: 2))
        byteCount = Int(input.byte(at: 3)) &<< 8 | Int(input.byte(at: 4))
    }

    /// Its bytes: also a protected TLS 1.3 record's additional data.
    package var bytes: InlineArray<5, UInt8> {
        @inline(__always) get {
            [
                type.rawValue, UInt8(truncatingIfNeeded: version &>> 8), UInt8(truncatingIfNeeded: version),
                UInt8(truncatingIfNeeded: byteCount &>> 8), UInt8(truncatingIfNeeded: byteCount),
            ]
        }
    }
}

extension KeyedAEAD {
    /// The suite's AEAD, keyed.
    init(keys: TLSTrafficKeys) {
        // Exhaustive: a new suite must say which cipher it is.
        self = switch keys.suite {
        case .aes128GCMSHA256, .aes256GCMSHA384: .aesGCM(AESGCM(key: keys.keyBytes))
        case .chaCha20Poly1305SHA256: .chaCha20Poly1305(ChaCha20Poly1305(key: keys.keyBytes))
        }
    }
}

/// One direction's record protection: the AEAD, the IV, and the record sequence, inside a ``TLSRecordSealer`` or
/// ``TLSRecordOpener``.
package struct TLSRecordProtection: Sendable, BitwiseCopyable {
    /// The cipher suite.
    package let suite: TLSCipherSuite
    var aead: KeyedAEAD
    var iv: InlineArray<12, UInt8>
    /// The next record's sequence number.
    package private(set) var sequence: UInt64 = 0
    /// The traffic secret the keys came from, if known: needed to update them.
    package private(set) var secret: TLSSecret?
    /// The records one key may protect (``TLSCipherSuite/recordLimit``; lower in tests).
    let recordLimit: UInt64

    /// Protection with `keys`, from the first record. Without the secret the keys can't be updated: once the suite's
    /// record limit is reached, sealing fails.
    ///
    /// - Parameter keys: The traffic keys.
    package init(keys: TLSTrafficKeys) {
        suite = keys.suite
        aead = KeyedAEAD(keys: keys)
        iv = keys.iv
        secret = nil
        recordLimit = keys.suite.recordLimit
    }

    /// Protection with the keys of a traffic secret, from the first record. With the secret, the keys can be
    /// updated (``update()``).
    ///
    /// - Parameters:
    ///   - secret: The traffic secret.
    ///   - recordLimit: The records per key; the suite's limit unless testing.
    package init(secret: TLSSecret, recordLimit: UInt64? = nil) {
        let keys = TLSTrafficKeys(secret: secret)
        suite = secret.suite
        aead = KeyedAEAD(keys: keys)
        iv = keys.iv
        self.secret = secret
        self.recordLimit = recordLimit ?? secret.suite.recordLimit
    }

    /// Whether the key has one record left, which the KeyUpdate itself needs: the sender must update it now.
    package var needsKeyUpdate: Bool { sequence >= recordLimit &- 1 }

    /// Moves to the next traffic secret's keys (RFC 8446, 7.2), from sequence number 0.
    ///
    /// - Precondition: The protection was made from a secret.
    package mutating func update() {
        precondition(secret != nil, "Updating keys needs the traffic secret")
        erasingDeadStack { moveToNextKeys() }
    }

    private mutating func moveToNextKeys() {
        guard var current = secret else { return }
        var next = current.updated
        var keys = TLSTrafficKeys(secret: next)
        aead = KeyedAEAD(keys: keys)
        iv = keys.iv
        secret = next
        // The local copies.
        current.clear()
        next.clear()
        secureZero(&keys)
        sequence = 0
    }

    /// Clears the secret, the IV, and the AEAD's key, once the last record under them is done. It can't be used afterwards.
    package mutating func clear() { secureZero(&self) }

    /// Seals `content` as one record of `type` into the start of `output`: header, then the encrypted content,
    /// type, and `padding` zeros, then the tag.
    ///
    /// - Parameters:
    ///   - content: At most 2¹⁴ bytes, less the padding.
    ///   - type: The content type.
    ///   - padding: Zeros added to hide the content's length.
    ///   - output: Room for the record: a 5-byte header, the content, its type byte, the padding, and a 16-byte tag.
    /// - Returns: The record's size.
    /// - Throws: ``TLSAlert/internalError`` if the key has protected its limit of records (update it first).
    /// - Precondition: The content and padding fit a record, and `output` has room.
    package mutating func seal(
        _ content: RawSpan, type: TLSContentType, padding: Int = 0, into output: inout MutableRawSpan
    ) throws(TLSAlert) -> Int {
        precondition(padding >= 0 && content.byteCount &+ padding <= TLSRecord.maximumPlaintext, "A record holds at most 2^14 bytes")
        guard sequence < recordLimit else { throw .internalError }
        let count = content.byteCount
        let encrypted = count &+ 1 &+ padding &+ TLSRecord.tagSize
        let total = TLSRecord.headerSize &+ encrypted
        precondition(output.byteCount >= total, "No room for the record")
        let header: InlineArray<5, UInt8> = [
            TLSContentType.applicationData.rawValue, 0x03, 0x03, UInt8(truncatingIfNeeded: encrypted &>> 8), UInt8(truncatingIfNeeded: encrypted),
        ]
        output.copyBytes(from: header.span.bytes, toByteOffset: 0)
        output.storeBytes(of: type.rawValue, toByteOffset: TLSRecord.headerSize &+ count, as: UInt8.self)
        for index in 0..<padding {
            output.storeBytes(of: 0 as UInt8, toByteOffset: TLSRecord.headerSize &+ count &+ 1 &+ index, as: UInt8.self)
        }
        let nonce = TLSRecord.nonce(iv, sequence: sequence)
        sequence &+= 1
        let plaintextEnd = TLSRecord.headerSize &+ count &+ 1 &+ padding
        var body = output._mutatingExtracting(TLSRecord.headerSize..<plaintextEnd)
        let tag = aead.seal(copying: content, to: &body, nonce: nonce.span.bytes, authenticating: header.span.bytes)
        output.copyBytes(from: tag.span.bytes, toByteOffset: plaintextEnd)
        return total
    }

    /// Opens the protected record whose header and body are given, decrypting the body into the start of
    /// `output`, and strips its padding.
    ///
    /// - Parameters:
    ///   - header: The record's 5-byte header (its additional data).
    ///   - body: The protected part: encrypted content, type, padding, then the tag.
    ///   - output: Room for the body less the tag.
    /// - Returns: The content type and the content's length (at the start of `output`).
    /// - Throws: ``TLSAlert/badRecordMAC`` if it doesn't authenticate; ``TLSAlert/recordOverflow`` if its content
    ///   is over 2¹⁴ bytes; ``TLSAlert/unexpectedMessage`` if it has no content type or an unknown one.
    package mutating func open(header: RawSpan, body: RawSpan, into output: inout MutableRawSpan) throws(TLSAlert) -> (type: TLSContentType, count: Int) {
        guard body.byteCount > TLSRecord.tagSize else { throw .badRecordMAC }
        let encryptedLength = body.byteCount &- TLSRecord.tagSize
        precondition(output.byteCount >= encryptedLength, "No room for the record's plaintext")
        let nonce = TLSRecord.nonce(iv, sequence: sequence)
        var plaintext = output._mutatingExtracting(0..<encryptedLength)
        do throws(BytesError) {
            try aead.open(
                copying: body.extracting(first: encryptedLength), to: &plaintext, nonce: nonce.span.bytes, authenticating: header,
                tag: body.extracting(droppingFirst: encryptedLength)
            )
        } catch {
            throw .badRecordMAC
        }
        sequence &+= 1
        // The inner plaintext: content, then the type, then zero padding.
        var end = encryptedLength
        while end > 0 && plaintext.bytes.byte(at: end &- 1) == 0 {
            end &-= 1
        }
        guard end > 0, let type = TLSContentType(rawValue: plaintext.bytes.byte(at: end &- 1)),
              type != .changeCipherSpec else {
            throw .unexpectedMessage
        }
        guard end &- 1 <= TLSRecord.maximumPlaintext else { throw .recordOverflow }
        return (type, end &- 1)
    }
}

// MARK: - Sealer

/// A pipeline stage that seals bytes into TLS 1.3 application-data records with the suite's AEAD.
///
/// Records hold up to 16 KB. A flush ends the current record, so each flushed message is one record (or more,
/// if longer than 16 KB). With nothing buffered and room in the output (and a full record's input or a
/// flush), a record is sealed straight into the output: plaintext copied in, encrypted in place, tag
/// appended. Otherwise the plaintext is buffered first.
///
/// Made from a traffic secret, it updates its keys itself before they reach their record limit (RFC 8446, 5.5),
/// sending a KeyUpdate first. Failures throw ``BytesError``.
public struct TLSRecordSealer: ~Copyable, Sendable {
    var protection: SecretCell<TLSRecordProtection>
    // Two buffers without memory until something waits in them: who flushes what it has into enough room never needs them. (Each is filled from empty and
    // emptied whole, or delivered to the end, so neither compacts.)
    /// Plaintext waiting to fill a record.
    var plaintext = ByteBuffer(capacity: 0, compactingBelow: 0)
    /// Sealed records waiting for room in the output: up to a KeyUpdate and a full record.
    var sealed = ByteBuffer(capacity: 0, compactingBelow: 0)
    /// Zeros added to each record (RFC 8446, 5.4).
    package var padding: Int = 0
    /// The alert to send for the last failure, if any.
    package private(set) var alert: TLSAlert?
    /// How many cores may seal at once. With more than one, a call given several full records' worth of input and
    /// room for them seals them in parallel, each straight into its place in the output; records keep their order and
    /// sequence numbers, so the stream is the same as with one.
    public var sealingLanes: Int = 1
    /// The fewest full records worth sealing in parallel: below that, waking the lanes costs more than it saves.
    static let minimumParallelRecords = 4

    /// Creates a sealer for one direction's keys. It can't update them: after the suite's record limit, sealing fails.
    ///
    /// - Parameter keys: The traffic keys.
    public init(keys: TLSTrafficKeys) {
        self.init(protection: TLSRecordProtection(keys: keys))
    }

    /// Creates a sealer for one direction's traffic secret, which updates its keys as needed.
    ///
    /// - Parameters:
    ///   - secret: The application traffic secret.
    ///   - recordLimit: The records per key; the suite's limit unless testing.
    package init(secret: TLSSecret, recordLimit: UInt64? = nil) {
        self.init(protection: TLSRecordProtection(secret: secret, recordLimit: recordLimit))
    }

    init(protection: TLSRecordProtection) {
        self.protection = SecretCell(protection)
    }

    private static var sealedByteCount: Int { 2 &* TLSRecord.size(content: TLSRecord.maximumPlaintext, padding: 0) &+ 256 }

    /// Frees the buffers nothing waits in: for a connection that may be idle for long. They come back when they're needed.
    ///
    /// They have what was sent, as plaintext and sealed, and no keys. Like all of a stream's bytes it isn't cleared.
    public mutating func releaseMemory() {
        if plaintext.isEmpty, plaintext.capacity > 0 { plaintext = ByteBuffer(capacity: 0, compactingBelow: 0) }
        if sealed.isEmpty, sealed.capacity > 0 { sealed = ByteBuffer(capacity: 0, compactingBelow: 0) }
    }

    /// The bytes its buffers take: for tests.
    package var bufferByteCount: Int { plaintext.capacity &+ sealed.capacity }

    /// The next record's sequence number.
    public var sequence: UInt64 { protection.value.sequence }
    /// The traffic secret the keys are from, if it's known: a copy, for tests.
    package var trafficSecret: TLSSecret? { protection.value.secret }

    /// Whether sealed records (an alert, a KeyUpdate, or data the output had no room for) wait for the next `transform`.
    package var hasSealedRecords: Bool { !sealed.isEmpty }

    /// Updates the keys now, sending a KeyUpdate (with `requested` asking the peer to update theirs too): as a
    /// response to the peer's request (``TLSRecordOpener/peerRequestedKeyUpdate``).
    ///
    /// - Parameter requested: Whether to ask the peer to update its keys as well.
    /// - Throws: ``TLSAlert/internalError`` if the sealer has no traffic secret.
    package mutating func updateKeys(requestingPeerUpdate requested: Bool = false) throws(TLSAlert) {
        guard protection.value.secret != nil else { throw .internalError }
        let message = TLSRecord.keyUpdate(requested: requested)
        try sealRecord(message.span.bytes, type: .handshake)
        protection.value.update()
    }

    /// Seals an alert record (`level` from the alert: warning for close_notify and user_canceled, fatal otherwise),
    /// delivered by the next `transform`.
    ///
    /// - Parameter alert: The alert to send.
    package mutating func send(_ alert: TLSAlert) {
        let message: InlineArray<2, UInt8> = [alert.isFatal ? 2 : 1, alert.rawValue]
        try? sealRecord(message.span.bytes, type: .alert)
    }

    /// Seals `content` into ``sealed``, updating the keys first if they're at their limit.
    mutating func sealRecord(_ content: RawSpan, type: TLSContentType) throws(TLSAlert) {
        sealed.reserveCapacity(Self.sealedByteCount)
        if protection.value.needsKeyUpdate {
            guard protection.value.secret != nil else { alert = .internalError; throw .internalError }
            let message = TLSRecord.keyUpdate(requested: false)
            try Self.seal(message.span.bytes, type: .handshake, padding: 0, protection: &protection.value, into: &sealed)
            protection.value.update()
        }
        try Self.seal(content, type: type, padding: padding, protection: &protection.value, into: &sealed)
    }

    /// Seals `content` as one record appended to `buffer`. (Static, taking what it needs: the content may be a span
    /// of the sealer's own plaintext buffer while the sealed buffer is filled.)
    static func seal(
        _ content: RawSpan, type: TLSContentType, padding: Int, protection: inout TLSRecordProtection, into buffer: inout ByteBuffer
    ) throws(TLSAlert) {
        let size = TLSRecord.size(content: content.byteCount, padding: padding)
        try buffer.fill { output throws(TLSAlert) in
            try output.withFreeCapacity(byteCount: size) { span, written throws(TLSAlert) in
                written = try protection.seal(content, type: type, padding: padding, into: &span)
            }
        }
    }

    /// Seals the buffered plaintext into ``sealed``.
    mutating func sealBuffered() throws(TLSAlert) {
        sealed.reserveCapacity(Self.sealedByteCount)
        if protection.value.needsKeyUpdate {
            guard protection.value.secret != nil else { alert = .internalError; throw .internalError }
            let message = TLSRecord.keyUpdate(requested: false)
            try Self.seal(message.span.bytes, type: .handshake, padding: 0, protection: &protection.value, into: &sealed)
            protection.value.update()
        }
        try Self.seal(plaintext.unread, type: .applicationData, padding: padding, protection: &protection.value, into: &sealed)
        plaintext.removeAll()
    }

    private mutating func deliverSealed(into output: inout OutputRawSpan) -> Int {
        let count = min(sealed.unreadByteCount, output.freeCapacity)
        guard count > 0 else { return 0 }
        output.append(copying: sealed.unread.extracting(0..<count))
        sealed.consume(count)
        return count
    }
}

extension TLSRecordSealer: ResettableByteTransform {
    /// Failures are ``BytesError/invalidValue``.
    public typealias Failure = BytesError

    /// Discards buffered plaintext and sealed bytes not yet delivered. The record sequence continues: with the
    /// same keys, restarting it would seal new records under nonces already used.
    public mutating func reset() {
        plaintext.removeAll()
        sealed.removeAll()
    }

    /// Seals `input` into records, appending them to `output`; `.flush` or `.finish` seals what's buffered.
    ///
    /// - Parameters:
    ///   - input: The next application data.
    ///   - output: Where to append records.
    ///   - flush: `.flush` or `.finish` to end the current record.
    /// - Returns: What was consumed and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` if a record can't be sealed: the keys are at their limit and can't be
    ///   updated.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var consumed = 0
        var produced = 0
        do throws(TLSAlert) {
            while true {
                produced &+= deliverSealed(into: &output)
                if !sealed.isEmpty {
                    return TransformProgress(consumed: consumed, produced: produced, status: .needsOutput)
                }
                let available = input.byteCount &- consumed
                if available > 0 {
                    let count = min(available, TLSRecord.maximumPlaintext &- padding)
                    let size = TLSRecord.size(content: count, padding: padding)
                    if sealingLanes > 1 && plaintext.isEmpty && count == TLSRecord.maximumPlaintext &- padding {
                        // Several full records at once, each sealed straight into its place in the output.
                        let batch = min(
                            available / count, output.freeCapacity / size,
                            Int(clamping: protection.value.recordLimit &- 1 &- min(protection.value.sequence, protection.value.recordLimit &- 1))
                        )
                        if batch >= Self.minimumParallelRecords {
                            let bytes = input.extracting(consumed..<(consumed &+ batch &* count))
                            let (padding, lanes) = (padding, sealingLanes)
                            output.withFreeCapacity(byteCount: batch &* size) { span, written in
                                protection.value.sealInParallel(bytes, count: batch, padding: padding, lanes: lanes, into: &span)
                                written = batch &* size
                            }
                            consumed &+= batch &* count
                            produced &+= batch &* size
                            continue
                        }
                    }
                    if plaintext.isEmpty && (count == TLSRecord.maximumPlaintext &- padding || flush != .none)
                        && output.freeCapacity >= size && !protection.value.needsKeyUpdate {
                        // Straight into the output.
                        let bytes = input.extracting(consumed..<(consumed &+ count))
                        let padding = padding
                        try output.withFreeCapacity(byteCount: size) { span, written throws(TLSAlert) in
                            written = try protection.value.seal(bytes, type: .applicationData, padding: padding, into: &span)
                        }
                        consumed &+= count
                        produced &+= size
                        continue
                    }
                    plaintext.reserveCapacity(TLSRecord.maximumPlaintext)
                    let take = min(available, plaintext.freeCapacity &- padding)
                    plaintext.append(copying: input.extracting(consumed..<(consumed &+ take)))
                    consumed &+= take
                    if plaintext.unreadByteCount &+ padding >= TLSRecord.maximumPlaintext {
                        try sealBuffered()
                    }
                    continue
                }
                if flush != .none && !plaintext.isEmpty {
                    try sealBuffered()
                    continue
                }
                return TransformProgress(consumed: consumed, produced: produced, status: flush == .finish ? .finished : .needsInput)
            }
        } catch {
            alert = error
            throw .invalidValue
        }
    }
}

// MARK: - Opener

/// A pipeline stage that opens TLS 1.3 records into their application data.
///
/// A record is a unit: it's opened only once all of it has arrived (its tag covers it all), straight into the
/// output: ciphertext copied in, tag checked, decrypted in place. Plaintext is never released before its record
/// is authenticated. Other content: a close_notify alert ends the stream (`.finished`); user_canceled, which says that one follows, is
/// passed over; another alert throws; a KeyUpdate updates the keys (the opener must have the traffic secret); NewSessionTicket messages are
/// skipped, or kept when asked to. Any failure throws ``BytesError/invalidValue`` or ``BytesError/mismatch``.
///
/// A handshake message may span records (RFC 8446, 5.1): its first part is kept until the rest arrives, in a buffer
/// allocated only then and capped at 256 KiB (a local limit, not the protocol's). Until it
/// completes, only handshake records may follow: anything else, the end of the input included, is an error. A KeyUpdate
/// must end its record, so no message spans a key change.
public struct TLSRecordOpener: ~Copyable, Sendable {
    var protection: SecretCell<TLSRecordProtection>
    /// The start of a handshake message whose rest is in later records; empty (no storage) otherwise.
    var handshakeCarry: [UInt8] = []
    /// The alert for the last failure: to send, or ``receivedAlert`` when the peer sent it.
    package private(set) var alert: TLSAlert?
    /// Whether ``alert`` came from the peer.
    package private(set) var receivedAlert = false
    /// The peer sent a KeyUpdate with `update_requested`: the sealer should update its keys
    /// (``TLSRecordSealer/updateKeys(requestingPeerUpdate:)``). Cleared by reading it with
    /// ``takePeerKeyUpdateRequest()``.
    package private(set) var peerRequestedKeyUpdate = false
    /// Whether the peer sent close_notify.
    package private(set) var isClosed = false
    /// Whether NewSessionTicket messages are kept for ``takeTickets()``.
    package var keepsTickets = false
    /// Their bodies: the first few, since whoever sends more than anyone takes gets no memory for them.
    private var tickets: [[UInt8]] = []
    private static var maximumTicketCount: Int { 4 }
    /// Whether to drop the unprotected change_cipher_spec records TLS 1.3 tolerates during a handshake.
    package var allowsChangeCipherSpec = false
    /// The user_canceled alerts so far.
    private var warningCount: UInt8 = 0

    /// Creates an opener for one direction's keys. It can't follow a KeyUpdate: one throws.
    ///
    /// - Parameter keys: The traffic keys.
    public init(keys: TLSTrafficKeys) {
        protection = SecretCell(TLSRecordProtection(keys: keys))
    }

    /// Creates an opener for one direction's traffic secret, which follows the peer's KeyUpdates.
    ///
    /// - Parameter secret: The application traffic secret.
    package init(secret: TLSSecret) {
        protection = SecretCell(TLSRecordProtection(secret: secret))
    }

    /// The traffic secret the keys are from, if it's known: a copy, for tests.
    package var trafficSecret: TLSSecret? { protection.value.secret }

    /// Reads and clears ``peerRequestedKeyUpdate``.
    package mutating func takePeerKeyUpdateRequest() -> Bool {
        defer { peerRequestedKeyUpdate = false }
        return peerRequestedKeyUpdate
    }

    /// Whether there are tickets to take.
    package var hasTickets: Bool { !tickets.isEmpty }

    /// The bodies of the NewSessionTicket messages since the last time, if they're kept.
    package mutating func takeTickets() -> [[UInt8]] {
        var taken: [[UInt8]] = []
        swap(&taken, &tickets)
        return taken
    }

    /// The longest handshake message kept while its records arrive, header included: 2¹⁸ bytes. A local limit (the
    /// protocol allows 2²⁴); the largest NewSessionTicket TLS 1.3 allows is about 131 KB. A longer one is a
    /// decode_error.
    package static var maximumHandshakeMessageByteCount: Int { 1 << 18 }

    /// The post-handshake messages a peer may send.
    enum HandshakeType: UInt8 {
        /// For resumption, which is the handshake's: skipped, or kept for it.
        case newSessionTicket = 4
        /// New keys: the last message of its record.
        case keyUpdate = 24
    }

    /// Handles a handshake record's messages, after the start of one an earlier record left: KeyUpdate (which must
    /// end the record) and NewSessionTicket; any other handshake message after the handshake is unexpected. A
    /// message the record leaves unfinished is kept for the next.
    mutating func handleHandshake(_ record: RawSpan) throws(TLSAlert) {
        guard !handshakeCarry.isEmpty else {
            let used = try handleHandshakeMessages(record)
            // A split message: its start, copied (the only allocation, and only for a split message).
            if used < record.byteCount { handshakeCarry.append(copying: record.extracting(droppingFirst: used)) }
            return
        }
        // Taken out while its messages are handled (they change the opener), and put back with what's left.
        var carry: [UInt8] = []
        swap(&carry, &handshakeCarry)
        carry.append(copying: record)
        let used = try handleHandshakeMessages(carry.span.bytes)
        carry.removeSubrange(0..<used)
        swap(&carry, &handshakeCarry)
    }

    /// Handles the whole messages at the start of `messages`, whose end is a record's end, and returns their length:
    /// less than `messages.byteCount` when the last is unfinished.
    mutating func handleHandshakeMessages(_ messages: RawSpan) throws(TLSAlert) -> Int {
        var reader = BigEndianBytesReader(messages)
        while !reader.isAtEnd {
            let start = reader.position
            // A type nothing here accepts is refused from its first byte, not buffered (up to the carry's cap) first.
            guard let first = try? reader.peek(Byte.self), HandshakeType(rawValue: first.rawValue) != nil else {
                throw .unexpectedMessage
            }
            // A type and a 3-byte length; then the body, all of it. (Neither read can fail otherwise.)
            guard let (type, length) = (try? reader.ifComplete({ header throws(BytesError) in
                try (header.read(UInt8.self), Int(header.read(UInt32.self, as: Byte3.self)))
            })) ?? nil else {
                return start.byteOffset
            }
            guard length <= Self.maximumHandshakeMessageByteCount &- 4 else { throw .decodeError }
            // A KeyUpdate is one byte long: any other length is refused before its body is buffered.
            guard type != HandshakeType.keyUpdate.rawValue || length == 1 else { throw .decodeError }
            guard var body = try Self.section(&reader, byteCount: length) else { return start.byteOffset }
            switch HandshakeType(rawValue: type) {
            case .newSessionTicket:
                if keepsTickets, tickets.count < Self.maximumTicketCount { tickets.append([UInt8](copying: messages.extracting((start.byteOffset &+ 4)..<(start.byteOffset &+ 4 &+ length)))) }
            case .keyUpdate:
                // `update_not_requested` (0) or `update_requested` (1), ending the record: no message spans the key change.
                guard let request = try? body.read(UInt8.self), body.isAtEnd, request <= 1 else { throw .decodeError }
                // A message after it in the same record would span the key change (RFC 8446, 5.1: unexpected_message).
                guard reader.isAtEnd, protection.value.secret != nil else { throw .unexpectedMessage }
                protection.value.update()
                if request == 1 { peerRequestedKeyUpdate = true }
            case nil:
                throw .unexpectedMessage
            }
        }
        return messages.byteCount
    }

    /// The next `byteCount` bytes as a section if they've all arrived (`readSectionIfComplete`), else nil.
    @_lifetime(copy reader)
    static func section(_ reader: inout BigEndianBytesReader, byteCount: Int) throws(TLSAlert) -> BigEndianBytesReader? {
        do throws(BytesError) {
            return try reader.readSectionIfComplete(byteCount: byteCount)
        } catch {
            throw .decodeError // Only for a negative count, which a length read from the data isn't.
        }
    }
}

extension TLSRecordOpener: ResettableByteTransform {
    /// Failures are ``BytesError/invalidValue`` (``BytesError/mismatch`` for records that don't authenticate,
    /// ``BytesError/insufficientData`` for a stream cut short).
    public typealias Failure = BytesError

    /// A whole record: header and up to 16,640 bytes of ciphertext and tag.
    public static var maximumUnitByteCount: Int { TLSRecord.headerSize &+ TLSRecord.maximumEncrypted }

    /// A record's body, opened straight into the output: up to 16,624 bytes.
    public static var minimumOutputCapacity: Int { TLSRecord.maximumEncrypted &- TLSRecord.tagSize }

    /// Discards the start of a handshake message split across records, if any: records themselves are opened whole.
    /// The record sequence continues, in step with a sealer's (``TLSRecordSealer/reset()``); ``reset(sequence:)``
    /// sets it.
    public mutating func reset() {
        handshakeCarry.removeAll()
    }

    /// Expects the next record to have sequence number `sequence`: to open records again (a replay, in a
    /// benchmark or a test). TLS itself rejects replays by never going back.
    public mutating func reset(sequence: UInt64) {
        protection.value.reset(sequence: sequence)
    }

    /// Opens the whole records in `input` into `output`; a partial record stays unconsumed.
    ///
    /// - Parameters:
    ///   - input: The next bytes received.
    ///   - output: Where to append application data.
    ///   - flush: `.finish` when the input has ended.
    /// - Returns: What was consumed and produced; `.finished` after a close_notify, or at `.finish` with every
    ///   record opened.
    /// - Throws: ``BytesError/mismatch`` for a record that fails authentication; ``BytesError/invalidValue`` for one
    ///   that's malformed or unexpected (a record other than handshake while a handshake message is split across
    ///   records, or a split message longer than 256 KiB), or an alert from the peer other than close_notify;
    ///   ``BytesError/insufficientData`` at `.finish` with a partial record or a split handshake message left.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var consumed = 0
        var produced = 0
        var reader = BigEndianBytesReader(input)
        do throws(TLSAlert) {
            while !isClosed {
                let start = reader.position // At `consumed`.
                // The header: type, legacy version (ignored, as RFC 8446 requires), length. Nothing else can fail.
                guard let (type, length) = (try? reader.ifComplete({ header throws(BytesError) in
                    let type = try header.read(UInt8.self)
                    try header.skip(byteCount: 2)
                    return try (type, Int(header.read(UInt16.self)))
                })) ?? nil else { break }
                let headerBytes = reader.bytes(since: start)
                guard length <= TLSRecord.maximumEncrypted else { throw TLSAlert.recordOverflow }
                guard let bodyReader = try Self.section(&reader, byteCount: length) else {
                    reader.rewind(to: start)
                    break
                }
                let body = bodyReader.span
                switch TLSContentType(rawValue: type) {
                case .applicationData:
                    break
                case .changeCipherSpec where allowsChangeCipherSpec && length == 1 && body.byte(at: 0) == 1:
                    // Not inside a handshake message split across records.
                    guard handshakeCarry.isEmpty else { throw TLSAlert.decodeError }
                    consumed = reader.byteOffset
                    continue
                default:
                    throw TLSAlert.unexpectedMessage
                }
                let encryptedLength = length &- TLSRecord.tagSize
                guard encryptedLength > 0 else { throw TLSAlert.badRecordMAC }
                guard output.freeCapacity >= encryptedLength else {
                    return TransformProgress(consumed: consumed, produced: produced, status: .needsOutput)
                }
                // Opened in the output's free capacity; only authenticated application data is kept.
                let (contentType, count) = try output.withFreeCapacity(byteCount: encryptedLength) { span, written throws(TLSAlert) in
                    let opened = try protection.value.open(header: headerBytes, body: body, into: &span)
                    // A handshake message split across records continues in the next record, before anything else.
                    guard opened.type == .handshake || handshakeCarry.isEmpty else { throw TLSAlert.unexpectedMessage }
                    written = opened.type == .applicationData ? opened.count : 0
                    if opened.type == .alert {
                        // An alert: exactly a level and a description.
                        guard opened.count == 2 else { throw TLSAlert.decodeError }
                        guard let received = TLSAlert(rawValue: span.bytes.byte(at: 1)) else { throw TLSAlert.illegalParameter }
                        if received == .userCanceled {
                            // RFC 8446, 6.1: whatever its level says, close_notify is to follow. (Java's sockets send both.) Until that has come nothing
                            // has ended, and a server could send it for ever.
                            warningCount &+= 1
                            guard Int(warningCount) <= TLS12RecordOpener.maximumWarningCount else { throw TLSAlert.unexpectedMessage }
                        } else {
                            receivedAlert = true
                            alert = received
                        }
                    } else if opened.type == .handshake {
                        // (Through a local: SwiftFormat's isEmpty rule rewrites a tuple's `count > 0`.)
                        let handshakeLength = opened.count
                        guard handshakeLength > 0 else { throw TLSAlert.unexpectedMessage }
                        try handleHandshake(span.bytes.extracting(first: handshakeLength))
                    }
                    return opened
                }
                consumed = reader.byteOffset
                produced &+= contentType == .applicationData ? count : 0
                if contentType == .alert, receivedAlert, let received = alert {
                    if received == .closeNotify {
                        isClosed = true
                        return TransformProgress(consumed: consumed, produced: produced, status: .finished)
                    }
                    throw received
                }
            }
        } catch {
            // A received alert was recorded as it was read; anything else is ours to send.
            if !(receivedAlert && alert == error) {
                receivedAlert = false
                alert = error
            }
            throw error == .badRecordMAC ? .mismatch : .invalidValue
        }
        if isClosed { return TransformProgress(consumed: consumed, produced: produced, status: .finished) }
        guard flush == .finish else { return TransformProgress(consumed: consumed, produced: produced, status: .needsInput) }
        // A partial record, or a handshake message whose rest never came.
        guard consumed == input.byteCount, handshakeCarry.isEmpty else {
            alert = .decodeError
            throw .insufficientData
        }
        return TransformProgress(consumed: consumed, produced: produced, status: .finished)
    }
}

extension TLSRecordProtection {
    /// Sets the next record's sequence number: to replay records in tests and benchmarks.
    package mutating func reset(sequence: UInt64) { self.sequence = sequence }

    /// Seals `count` full records of application data (`2¹⁴ − padding` bytes each) from `input` into `output` on up
    /// to `lanes` cores at once, with the sequence numbers they'd have one after another.
    ///
    /// Records are independent once their sequence numbers are fixed, and full ones have a known size, so each lane
    /// seals its records straight into their places in the output: no copy, no reordering.
    ///
    /// - Precondition: `count` records fit before the key's limit, `input` holds them, and `output` has room.
    mutating func sealInParallel(_ input: RawSpan, count: Int, padding: Int, lanes: Int, into output: inout MutableRawSpan) {
        let content = TLSRecord.maximumPlaintext &- padding
        let size = TLSRecord.size(content: content, padding: padding)
        precondition(input.byteCount >= count &* content && output.byteCount >= count &* size, "Not enough input or room")
        precondition(sequence &+ UInt64(count) < recordLimit, "The batch would reach the key's record limit")
        let template = self
        // Unsafe: the input and output lent to the lanes as pointers. Safe: each lane reads and writes only its own
        // records' ranges (disjoint, within the bounds checked above), and `concurrentPerform` returns once every lane
        // is done, inside the closures that lend them.
        unsafe input.withLentBytes { source in
            unsafe output.withLentBytes { target in
                DispatchQueue.concurrentPerform(iterations: min(lanes, count)) { lane in
                    let (input, output) = unsafe (source.buffer.baseAddress!, target.buffer.baseAddress!)
                    // Its copies of the key are on another thread's stack, which nothing else clears.
                    erasingDeadStack {
                        var record = lane
                        while record < count {
                            var protection = template
                            protection.sequence &+= UInt64(record)
                            let plaintext = unsafe RawSpan(_unsafeStart: input + record &* content, byteCount: content)
                            var destination = unsafe MutableRawSpan(_unsafeStart: output + record &* size, byteCount: size)
                            // Can't throw: the sequence stays below the limit (checked above).
                            _ = try! protection.seal(plaintext, type: .applicationData, padding: padding, into: &destination)
                            record &+= lanes
                        }
                    }
                }
            }
        }
        sequence &+= UInt64(count)
    }
}
