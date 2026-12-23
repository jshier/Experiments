package import Bytes

// TLS 1.2's record protection with an AEAD (RFC 5246, 6.2.3.3), beside TLS 1.3's in `TLSRecord.swift`: the content type is
// the header's, there's no padding, the additional data is the sequence number and the header with the plaintext's length,
// and AES-GCM's records carry the last eight bytes of their nonce.

/// One direction's TLS 1.2 record protection: the AEAD, the IV, and the record sequence, from ChangeCipherSpec on.
package struct TLS12RecordProtection: Sendable {
    var aead: KeyedAEAD
    let iv: InlineArray<12, UInt8>
    /// The part of the nonce each record carries: eight bytes for AES-GCM (RFC 5288, 3), none for ChaCha20-Poly1305 (RFC
    /// 7905, 2).
    let explicitNonceByteCount: Int
    /// The next record's sequence number.
    package private(set) var sequence: UInt64 = 0
    /// The records the key may protect. TLS 1.2 has no way to change it without renegotiating: past it, sealing fails (RFC
    /// 9325, 4.4).
    let recordLimit: UInt64

    /// Protection with `keys`, from the first record after ChangeCipherSpec.
    package init(keys: TLSTrafficKeys, recordLimit: UInt64? = nil) {
        aead = KeyedAEAD(keys: keys)
        iv = keys.iv
        explicitNonceByteCount = keys.suite == .chaCha20Poly1305SHA256 ? 0 : 8
        self.recordLimit = recordLimit ?? keys.suite.recordLimit
    }

    /// What a record's body has besides its content: the nonce's explicit part and the tag.
    package var overhead: Int { explicitNonceByteCount &+ TLSRecord.tagSize }
    /// The most a record's body may be: its content is at most 2¹⁴ bytes. (RFC 5246 allows a cipher 2,048 more, which no AEAD
    /// here adds.)
    package var maximumEncrypted: Int { TLSRecord.maximumPlaintext &+ overhead }
    /// A record's size for `count` bytes of content.
    package func size(content count: Int) -> Int { TLSRecord.headerSize &+ overhead &+ count }

    /// Expects or makes the record numbered `sequence` next: to replay records in tests and benchmarks.
    package mutating func reset(sequence: UInt64) { self.sequence = sequence }

    /// `seq_num + TLSCompressed.type + TLSCompressed.version + TLSCompressed.length`.
    @inline(__always)
    private func additionalData(_ type: TLSContentType, _ count: Int) -> InlineArray<13, UInt8> {
        var data = InlineArray<13, UInt8>(repeating: 0)
        for index in 0..<8 {
            data[index] = UInt8(truncatingIfNeeded: sequence &>> UInt64(56 &- 8 &* index))
        }
        data[8] = type.rawValue
        data[9] = 3
        data[10] = 3
        data[11] = UInt8(truncatingIfNeeded: count &>> 8)
        data[12] = UInt8(truncatingIfNeeded: count)
        return data
    }

    /// Seals `content` as one record of `type` into the start of `output`.
    ///
    /// AES-GCM's explicit nonce is the sequence number: never the same twice under a key (RFC 9325, 7.2.1).
    ///
    /// - Returns: The record's size.
    /// - Throws: ``TLSAlert/internalError`` if the key has protected its limit of records (two alerts more are allowed).
    /// - Precondition: `content` is at most 2¹⁴ bytes, and `output` has room for ``size(content:)``.
    package mutating func seal(_ content: RawSpan, type: TLSContentType, into output: inout MutableRawSpan) throws(TLSAlert) -> Int {
        let count = content.byteCount
        let total = size(content: count)
        precondition(count <= TLSRecord.maximumPlaintext && output.byteCount >= total, "A record holds at most 2^14 bytes, and needs room")
        // (An alert, the connection's last word, goes out past it: without close_notify the server can't tell an end from a cut.)
        guard sequence < recordLimit || type == .alert && sequence &- recordLimit < 2 else { throw .internalError }
        let length = overhead &+ count
        let header: InlineArray<5, UInt8> = [type.rawValue, 3, 3, UInt8(truncatingIfNeeded: length &>> 8), UInt8(truncatingIfNeeded: length)]
        output.copyBytes(from: header.span.bytes, toByteOffset: 0)
        // The IV's last eight bytes are zero for AES-GCM: the nonce is the salt and the sequence number, as sent.
        let nonce = TLSRecord.nonce(iv, sequence: sequence)
        let start = TLSRecord.headerSize &+ explicitNonceByteCount
        if explicitNonceByteCount != 0 { output.copyBytes(from: nonce.span.bytes.extracting(4..<12), toByteOffset: TLSRecord.headerSize) }
        output.copyBytes(from: content, toByteOffset: start)
        let data = additionalData(type, count)
        sequence &+= 1
        var body = output._mutatingExtracting(start..<(start &+ count))
        let tag = aead.seal(&body, nonce: nonce.span.bytes, authenticating: data.span.bytes)
        output.copyBytes(from: tag.span.bytes, toByteOffset: start &+ count)
        return total
    }

    /// Opens the record whose type and body are given, decrypting its content into the start of `output`.
    ///
    /// - Parameters:
    ///   - type: The header's content type. (Its version is checked to be 0x0303 by the caller.)
    ///   - body: What follows the header.
    ///   - output: Room for the body less ``overhead``.
    /// - Returns: The content's length.
    /// - Throws: ``TLSAlert/badRecordMAC`` if it doesn't authenticate, ``TLSAlert/recordOverflow`` if it's too long.
    package mutating func open(_ type: TLSContentType, body: RawSpan, into output: inout MutableRawSpan) throws(TLSAlert) -> Int {
        guard body.byteCount >= overhead else { throw .badRecordMAC }
        guard body.byteCount <= maximumEncrypted else { throw .recordOverflow }
        let count = body.byteCount &- overhead
        precondition(output.byteCount >= count, "No room for the record's plaintext")
        var number = sequence
        if explicitNonceByteCount != 0 {
            // The peer's to choose (RFC 5288, 3): it goes where the sequence number would.
            number = 0
            for index in 0..<8 {
                number = number &<< 8 | UInt64(body.byte(at: index))
            }
        }
        let nonce = TLSRecord.nonce(iv, sequence: number)
        let data = additionalData(type, count)
        output.copyBytes(from: body.extracting(explicitNonceByteCount..<(explicitNonceByteCount &+ count)), toByteOffset: 0)
        var plaintext = output._mutatingExtracting(0..<count)
        do throws(BytesError) {
            try aead.open(&plaintext, nonce: nonce.span.bytes, authenticating: data.span.bytes, tag: body.extracting(droppingFirst: explicitNonceByteCount &+ count))
        } catch {
            throw .badRecordMAC
        }
        sequence &+= 1
        return count
    }
}

/// Opens TLS 1.2 records into their application data once the handshake is done, straight into the caller's output, as
/// ``TLSRecordOpener`` does TLS 1.3's. Nothing is released before its record is authenticated.
package struct TLS12RecordOpener: ~Copyable, Sendable {
    var protection: TLS12RecordProtection
    /// Whether the error thrown is an alert the peer sent, rather than one to send it.
    package private(set) var receivedAlert = false
    /// Whether the peer sent close_notify.
    package private(set) var isClosed = false
    private var helloRequested = false
    private var warningCount = 0

    /// Goes on from the protection that opened the peer's Finished.
    package init(protection: TLS12RecordProtection) {
        self.protection = protection
    }

    /// The warnings a peer may send that don't end the connection: a local limit (OpenSSL's is 5 in a row).
    package static var maximumWarningCount: Int { 8 }

    /// Whether the peer has sent a HelloRequest since the last call: it's to be told that there's no renegotiation.
    package mutating func takeHelloRequest() -> Bool {
        defer { helloRequested = false }
        return helloRequested
    }

    /// As ``TLS12RecordProtection/reset(sequence:)``.
    package mutating func reset(sequence: UInt64) { protection.reset(sequence: sequence) }

    /// Opens the whole records in `input` into `output`; a partial record stays unconsumed.
    ///
    /// - Returns: What was consumed and produced, and why it returned: `.finished` after a close_notify.
    /// - Throws: The alert to send, or the peer's (``receivedAlert``).
    package mutating func open(_ input: RawSpan, into output: inout OutputRawSpan) throws(TLSAlert) -> TransformProgress {
        var consumed = 0
        var produced = 0
        while !isClosed {
            let rest = input.extracting(droppingFirst: consumed)
            guard let header = try TLS12RecordHeader(rest) else { break }
            // No ChangeCipherSpec after the handshake's: there's no renegotiation.
            guard header.type != .changeCipherSpec else { throw .unexpectedMessage }
            guard header.length <= protection.maximumEncrypted else { throw .recordOverflow }
            guard header.length >= protection.overhead else { throw .badRecordMAC }
            guard rest.byteCount >= header.size else { break }
            let count = header.length &- protection.overhead
            guard output.freeCapacity >= count else {
                return TransformProgress(consumed: consumed, produced: produced, status: .needsOutput)
            }
            try output.withFreeCapacity(byteCount: count) { span, written throws(TLSAlert) in
                let opened = try protection.open(header.type, body: rest.extracting(TLSRecord.headerSize..<header.size), into: &span)
                if header.type == .applicationData {
                    written = opened
                } else {
                    try handle(header.type, span.bytes.extracting(first: opened))
                }
            }
            consumed &+= header.size
            if header.type == .applicationData { produced &+= count }
        }
        return TransformProgress(consumed: consumed, produced: produced, status: isClosed ? .finished : .needsInput)
    }

    private mutating func handle(_ type: TLSContentType, _ content: RawSpan) throws(TLSAlert) {
        guard type == .alert else {
            // Only HelloRequest: a type and a length, all zero.
            guard content.byteCount == 4, content.byte(at: 0) == 0 else { throw .unexpectedMessage }
            guard content.byte(at: 1) | content.byte(at: 2) | content.byte(at: 3) == 0 else { throw .decodeError }
            helloRequested = true
            return
        }
        let (alert, isWarning) = try TLSAlert.parse(tls12: content)
        guard alert != .closeNotify else {
            isClosed = true
            return
        }
        if !isWarning, let alert {
            receivedAlert = true
            throw alert
        }
        warningCount &+= 1
        guard warningCount <= Self.maximumWarningCount else { throw .unexpectedMessage }
    }
}

/// A TLS 1.2 record's header.
package struct TLS12RecordHeader {
    package let type: TLSContentType
    /// The body's length.
    package let length: Int
    /// The whole record's.
    package var size: Int { TLSRecord.headerSize &+ length }

    /// The header at the start of `input`, or nil if it isn't all there. A type that isn't one is refused from its first byte.
    package init?(_ input: RawSpan) throws(TLSAlert) {
        guard !input.isEmpty else { return nil }
        guard let type = TLSContentType(rawValue: input.byte(at: 0)) else { throw .unexpectedMessage }
        guard input.byteCount >= TLSRecord.headerSize else { return nil }
        guard input.byte(at: 1) == 3, input.byte(at: 2) == 3 else { throw .protocolVersion }
        self.type = type
        length = Int(input.byte(at: 3)) &<< 8 | Int(input.byte(at: 4))
    }
}

package extension TLSAlert {
    /// The alert in a TLS 1.2 record, and whether it only warns: unlike TLS 1.3's, a warning needn't end the connection (RFC
    /// 5246, 7.2), and one nobody here knows is `nil`.
    static func parse(tls12 content: RawSpan) throws(TLSAlert) -> (alert: TLSAlert?, isWarning: Bool) {
        guard content.byteCount == 2 else { throw .decodeError }
        let level = content.byte(at: 0)
        let alert = TLSAlert(rawValue: content.byte(at: 1))
        guard level == 1 || level == 2 && alert != nil else { throw .illegalParameter }
        return (alert, level == 1)
    }
}
