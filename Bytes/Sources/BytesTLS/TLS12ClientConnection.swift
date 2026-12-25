import Bytes
import BytesCrypto

// TLS 1.2's records under a `TLSClientConnection` (RFC 5246, 6): the handshake's from ServerHello on, ChangeCipherSpec where
// it belongs, and application data, opened and sealed straight in the caller's output as TLS 1.3's is.

/// Each direction's protection: the server's from its ChangeCipherSpec, the client's from its own.
struct TLS12Records: ~Copyable, Sendable {
    /// Opens the server's Finished; then ``opener`` goes on from it.
    var reading = SecretCell<TLS12RecordProtection?>(nil)
    var writing = SecretCell<TLS12RecordProtection?>(nil)
    /// What a record of `writing`'s has besides its content.
    var overhead = 0
    /// Opens application data, once connected.
    var opener: TLS12RecordOpener?
    /// The warnings received during the handshake.
    var warningCount = 0
}

extension TLSClientConnection {
    // MARK: Handshake

    /// Handles the handshake record at the start of `input`, once the server has chosen TLS 1.2, and returns its length, or nil
    /// if it isn't all there.
    mutating func receiveHandshakeRecord12(_ input: RawSpan) throws(TLSClientError) -> Int? {
        let start: TLSRecordHeader?
        do throws(TLSAlert) { start = try TLSRecordHeader(tls12: input) } catch { throw .failed(error) }
        guard let header = start else { return nil }
        guard header.byteCount <= records12.reading.value?.maximumEncrypted ?? TLSRecord.maximumPlaintext else { throw .failed(.recordOverflow) }
        // Refused from its header: application data before the server's Finished, and ChangeCipherSpec anywhere but in its place.
        guard header.type != .applicationData,
              header.type != .changeCipherSpec || (records12.reading.value == nil && handshake.expectsChangeCipherSpec) else { throw .failed(.unexpectedMessage) }
        guard input.byteCount >= header.recordByteCount else { return nil }
        let body = input.extracting(5..<header.recordByteCount)
        if header.type == .changeCipherSpec {
            guard header.byteCount == 1, body.byte(at: 0) == 1 else { throw .failed(.illegalParameter) }
            guard let keys = handshake.secrets.value.serverKeys12 else { throw .failed(.internalError) }
            records12.reading.value = TLS12RecordProtection(keys: keys)
            return header.recordByteCount
        }
        guard records12.reading.value != nil else {
            try receiveContent12(header.type, body, at: .initial)
            return header.recordByteCount
        }
        // Out of `self` while its message is handled.
        var scratch: [UInt8] = []
        swap(&scratch, &self.scratch)
        defer { swap(&scratch, &self.scratch) }
        if scratch.isEmpty { scratch = [UInt8](repeating: 0, count: TLSRecord.maximumPlaintext) }
        var count = 0
        do throws(TLSAlert) {
            var span = scratch.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            count = try records12.reading.value?.open(header.type, body: body, into: &raw) ?? 0
        } catch {
            throw .failed(error)
        }
        try receiveContent12(header.type, scratch.span.bytes.extracting(first: count), at: .handshake)
        return header.recordByteCount
    }

    private mutating func receiveContent12(_ type: TLSContentType, _ content: RawSpan, at level: TLSEncryptionLevel) throws(TLSClientError) {
        guard type == .alert else {
            guard !content.isEmpty else { throw .failed(.unexpectedMessage) }
            return try handshake.receive(content, at: level)
        }
        guard !handshake.hasPartialMessage else { throw .failed(.unexpectedMessage) }
        let alert: TLSAlert?, isWarning: Bool
        do throws(TLSAlert) { (alert, isWarning) = try TLSAlert.parse(tls12: content) } catch { throw .failed(error) }
        if let alert, !isWarning || alert == .closeNotify { throw .peerAlert(alert) }
        try countWarning12()
    }

    /// One more warning that changes nothing: a server may send a few (unrecognized_name, mostly), not any number.
    mutating func countWarning12() throws(TLSClientError) {
        records12.warningCount &+= 1
        guard records12.warningCount <= TLS12RecordOpener.maximumWarningCount else { throw .failed(.unexpectedMessage) }
    }

    /// Takes what the handshake has produced: this side's flight, and at the end the keys for data.
    mutating func advance12() throws(TLSClientError) {
        // Records of TLS 1.3's compatibility mode, dropped before the server chose: in TLS 1.2 there's no such thing.
        guard ignoredRecordCount == 0 else { throw .failed(.unexpectedMessage) }
        let exchange = handshake.takeOutput(at: .initial), finished = handshake.takeOutput(at: .handshake)
        if !finished.isEmpty, let keys = handshake.secrets.value.clientKeys12 {
            // (Nothing before it in a resumed one.)
            if !exchange.isEmpty { queuePlain(messages: exchange.span.bytes) }
            let one: InlineArray<1, UInt8> = [1]
            queuePlain(.changeCipherSpec, one.span.bytes)
            records12.writing.value = TLS12RecordProtection(keys: keys, recordLimit: recordLimit)
            records12.overhead = records12.writing.value!.size(content: 0)
            try queueSealed12(finished.span.bytes, .handshake)
        }
        guard handshake.status == .complete, let reading = records12.reading.value else { return }
        records12.opener = TLS12RecordOpener(protection: reading)
        records12.reading.clear()
        handshake.forgetSecrets()
        scratch = []
    }

    /// Queues a record of at most 2¹⁴ bytes under this side's keys.
    mutating func queueSealed12(_ content: RawSpan, _ type: TLSContentType) throws(TLSClientError) {
        guard records12.writing.value != nil else { return }
        let size = records12.overhead &+ content.byteCount
        let start = pending.count
        pending.append(contentsOf: repeatElement(0, count: size))
        var span = pending.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        var room = raw._mutatingExtracting(droppingFirst: start)
        do throws(TLSAlert) {
            _ = try records12.writing.value?.seal(content, type: type, into: &room)
        } catch {
            pending.removeSubrange(start...)
            throw .failed(error)
        }
    }

    // MARK: Data

    /// Opens application records into `output`, and answers a HelloRequest.
    mutating func receiveData12(_ input: RawSpan, into output: inout OutputRawSpan) throws(TLSClientError) -> TransformProgress {
        do throws(TLSAlert) {
            // (Never nil here: `receive` checked.)
            let progress = try records12.opener!.open(input, into: &output)
            // RFC 5246, 7.4.1.1: renegotiation is declined, with a warning. One answers any number of requests before it's
            // written.
            if records12.opener!.takeHelloRequest(), !isWriteClosed, pendingOffset == pending.count { queueAlert(.noRenegotiation) }
            if progress.status == .finished { isPeerClosed = true }
            return progress
        } catch {
            throw fail(records12.opener.receivedAlert ? .peerAlert(error) : .failed(error))
        }
    }

    /// The least content worth a record of its own while there's more.
    private static var leastContentByteCount: Int { 1024 }

    /// Seals `plaintext` into `output`, a record at a time, each full or ending with `plaintext` or the output's room.
    mutating func writeData12(_ plaintext: RawSpan, into output: inout OutputRawSpan) throws(TLSClientError) -> TransformProgress {
        var consumed = 0, produced = 0
        let overhead = records12.overhead
        while consumed < plaintext.byteCount {
            let available = min(plaintext.byteCount &- consumed, TLSRecord.maximumPlaintext)
            let room = output.freeCapacity &- overhead
            guard room >= min(available, Self.leastContentByteCount) else {
                // A caller with more room to give gives it. One with none at all gets the record piece by piece.
                guard output.byteCount == 0 else { break }
                let piece = min(available, Self.leastContentByteCount)
                do throws(TLSClientError) {
                    try queueSealed12(plaintext.extracting(consumed..<(consumed &+ piece)), .applicationData)
                } catch {
                    throw fail(error)
                }
                consumed &+= piece
                produced &+= deliverPending(into: &output)
                break
            }
            let count = min(available, room)
            let content = plaintext.extracting(consumed..<(consumed &+ count))
            do throws(TLSAlert) {
                try output.withFreeCapacity(byteCount: overhead &+ count) { span, written throws(TLSAlert) in
                    written = try records12.writing.value!.seal(content, type: .applicationData, into: &span)
                }
            } catch {
                throw fail(.failed(error)) // Only a key at its limit.
            }
            consumed &+= count
            produced &+= overhead &+ count
        }
        let isDone = consumed == plaintext.byteCount && pendingOffset == pending.count
        return TransformProgress(consumed: consumed, produced: produced, status: isDone ? .needsInput : .needsOutput)
    }
}

// As `TLSRecordOpener?`'s: a `switch` over `self` borrows, optional chaining would consume it.
private extension TLS12RecordOpener? {
    var receivedAlert: Bool {
        switch self {
        case let .some(opener): opener.receivedAlert
        case .none: false
        }
    }
}
