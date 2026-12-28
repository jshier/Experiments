import Bytes
import BytesCrypto
import BytesTestSupport
import Foundation
import Testing

// TLS 1.3: RFC 8448's simple 1-RTT handshake trace replayed byte for byte (every secret of the key schedule, the
// traffic keys, and each protected record the trace sends, sealed and opened), then the record layer's rules:
// alerts, padding, malformed records, and key updates, for all three suites.

extension TLSSecret {
    var array: [UInt8] { Array(unsafeUninitializedCapacity: bytes.byteCount) { buffer, count in
        for index in 0..<bytes.byteCount {
            buffer[index] = bytes.load(fromByteOffset: index, as: UInt8.self)
        }
        count = bytes.byteCount
    } }
}

/// Seals `content` as one record with `protection`.
func sealRecord(_ protection: inout TLSRecordProtection, _ content: [UInt8], type: TLSContentType, padding: Int = 0) throws -> [UInt8] {
    var record = [UInt8](repeating: 0, count: TLSRecord.size(content: content.count, padding: padding))
    var raw = record.mutableBytes
    _ = try protection.seal(content.span.bytes, type: type, padding: padding, into: &raw)
    return record
}

/// Opens one whole record with `protection`.
func openRecord(_ protection: inout TLSRecordProtection, _ record: [UInt8]) throws -> (TLSContentType, [UInt8]) {
    var plaintext = [UInt8](repeating: 0, count: record.count)
    var raw = plaintext.mutableBytes
    let (type, count) = try protection.open(header: record.span.bytes.extracting(0..<5), body: record.span.bytes.extracting(5...), into: &raw)
    return (type, Array(plaintext.prefix(count)))
}

@Suite struct TLSTests {
    /// RFC 8448, section 3: the key schedule from the shared secret and transcript hashes.
    @Test func rfc8448KeySchedule() throws {
        let rfc = try RFC8448()
        var schedule = TLSKeySchedule(suite: .aes128GCMSHA256)
        #expect(schedule.current.array == rfc.value("{server}  extract secret \"early\"", "secret"))

        schedule.addSharedSecret(rfc.value("{server}  extract secret \"handshake\"", "IKM").span.bytes)
        #expect(schedule.current.array == rfc.value("{server}  extract secret \"handshake\"", "secret"))

        let helloHash = rfc.value("{server}  derive secret \"tls13 c hs traffic\"", "hash")
        let clientHandshake = schedule.secret("c hs traffic", transcriptHash: helloHash.span.bytes)
        let serverHandshake = schedule.secret("s hs traffic", transcriptHash: helloHash.span.bytes)
        #expect(clientHandshake.array == rfc.value("{server}  derive secret \"tls13 c hs traffic\"", "expanded"))
        #expect(serverHandshake.array == rfc.value("{server}  derive secret \"tls13 s hs traffic\"", "expanded"))

        let keys = TLSTrafficKeys(secret: serverHandshake)
        #expect(Array(keys.key.array.prefix(16)) == rfc.value("{server}  derive write traffic keys for handshake data", "key expanded"))
        #expect(keys.iv.array == rfc.value("{server}  derive write traffic keys for handshake data", "iv expanded"))

        schedule.finishHandshakeSecrets()
        #expect(schedule.current.array == rfc.value("{server}  extract secret \"master\"", "secret"))

        let finishedHash = rfc.value("{server}  derive secret \"tls13 c ap traffic\"", "hash")
        #expect(schedule.secret("c ap traffic", transcriptHash: finishedHash.span.bytes).array
            == rfc.value("{server}  derive secret \"tls13 c ap traffic\"", "expanded"))
        #expect(schedule.secret("s ap traffic", transcriptHash: finishedHash.span.bytes).array
            == rfc.value("{server}  derive secret \"tls13 s ap traffic\"", "expanded"))
        #expect(schedule.secret("exp master", transcriptHash: finishedHash.span.bytes).array
            == rfc.value("{server}  derive secret \"tls13 exp master\"", "expanded"))
        let resumptionHash = rfc.value("{client}  derive secret \"tls13 res master\"", "hash")
        #expect(schedule.secret("res master", transcriptHash: resumptionHash.span.bytes).array
            == rfc.value("{client}  derive secret \"tls13 res master\"", "expanded"))
    }

    /// RFC 8448, section 3: every protected record of the trace, sealed to its bytes and opened back.
    @Test func rfc8448Records() throws {
        let rfc = try RFC8448()
        var schedule = TLSKeySchedule(suite: .aes128GCMSHA256)
        schedule.addSharedSecret(rfc.value("{server}  extract secret \"handshake\"", "IKM").span.bytes)
        let helloHash = rfc.value("{server}  derive secret \"tls13 c hs traffic\"", "hash").span.bytes
        let clientHandshake = schedule.secret("c hs traffic", transcriptHash: helloHash)
        let serverHandshake = schedule.secret("s hs traffic", transcriptHash: helloHash)
        schedule.finishHandshakeSecrets()
        let finishedHash = rfc.value("{server}  derive secret \"tls13 c ap traffic\"", "hash").span.bytes
        let clientApplication = schedule.secret("c ap traffic", transcriptHash: finishedHash)
        let serverApplication = schedule.secret("s ap traffic", transcriptHash: finishedHash)

        // (heading, occurrence, secret, content type, sequence number)
        let records: [(String, Int, TLSSecret, TLSContentType, UInt64)] = [
            ("{server}  send handshake record", 2, serverHandshake, .handshake, 0), // EncryptedExtensions … Finished
            ("{client}  send handshake record", 2, clientHandshake, .handshake, 0), // client Finished
            ("{server}  send handshake record", 3, serverApplication, .handshake, 0), // NewSessionTicket
            ("{client}  send application_data record", 1, clientApplication, .applicationData, 0),
            ("{server}  send application_data record", 1, serverApplication, .applicationData, 1),
            ("{client}  send alert record", 1, clientApplication, .alert, 1), // close_notify
            ("{server}  send alert record", 1, serverApplication, .alert, 2),
        ]
        for (heading, occurrence, secret, type, sequence) in records {
            let payload = rfc.value(heading, "payload", occurrence: occurrence)
            let complete = rfc.value(heading, "complete record", occurrence: occurrence)
            var sealer = TLSRecordProtection(secret: secret)
            sealer.reset(sequence: sequence)
            #expect(try sealRecord(&sealer, payload, type: type) == complete, "\(heading) #\(occurrence)")
            var opener = TLSRecordProtection(secret: secret)
            opener.reset(sequence: sequence)
            let (openedType, content) = try openRecord(&opener, complete)
            #expect(openedType == type && content == payload, "\(heading) #\(occurrence)")
        }

        // The server's Finished: its finished_key, and its verify data over the transcript of ClientHello, ServerHello,
        // and the server's flight up to Finished (the last 36 bytes of that record's payload are the Finished message).
        let section = "{server}  calculate finished \"tls13 finished\""
        #expect(serverHandshake.finishedKey.array == rfc.value(section, "expanded"))
        var transcript = TLSTranscript(suite: .aes128GCMSHA256)
        transcript.add(rfc.value("{client}  send handshake record", "payload", occurrence: 1).span.bytes)
        transcript.add(rfc.value("{server}  send handshake record", "payload", occurrence: 1).span.bytes)
        let flight = rfc.value("{server}  send handshake record", "payload", occurrence: 2)
        transcript.add(flight.span.bytes.extracting(0..<(flight.count - 36)))
        let verifyData = serverHandshake.finishedKey.verifyData(transcriptHash: transcript.hash.bytes)
        #expect(verifyData.array == rfc.value(section, "finished"))
        #expect(verifyData.array == Array(flight.suffix(32)))
        // And with the Finished message, the transcript hash the application secrets were derived from.
        transcript.add(flight.span.bytes.extracting((flight.count - 36)...))
        #expect(transcript.hash.array == rfc.value("{server}  derive secret \"tls13 c ap traffic\"", "hash"))
    }

    /// Records and their tampering, alerts, and limits, through the stages.
    @Test(arguments: TLSCipherSuite.allCases)
    func recordStagesRoundTrip(suite: TLSCipherSuite) throws {
        let secret = TLSSecret([UInt8](repeating: 7, count: suite.hashByteCount).span.bytes, suite: suite)
        var sealer = TLSRecordSealer(secret: secret)
        var opener = TLSRecordOpener(secret: secret)
        var rng = SplitMix64(seed: UInt64(suite.rawValue))
        let message = rng.bytes(40_000)
        var wire: [UInt8] = []
        _ = try sealer.transform(message.span.bytes.extracting(0..<10), appending: &wire, flush: .flush)
        _ = try sealer.transform(message.span.bytes.extracting(10...), appending: &wire, flush: .flush)
        sealer.send(.closeNotify)
        _ = try sealer.transform(RawSpan(), appending: &wire, flush: .none)
        var plaintext: [UInt8] = []
        let progress = try opener.transform(wire.span.bytes, appending: &plaintext, flush: .none)
        #expect(plaintext == message)
        #expect(progress.status == .finished && opener.isClosed && opener.alert == .closeNotify && opener.receivedAlert)

        // Any altered byte fails authentication: bad_record_mac.
        for index in [0, 5, 100, wire.count - 30] {
            var altered = wire
            altered[index] ^= 0x40
            var fresh = TLSRecordOpener(secret: secret)
            var output: [UInt8] = []
            #expect(throws: BytesError.self) { _ = try fresh.transform(altered.span.bytes, appending: &output, flush: .none) }
            #expect(fresh.alert != nil && !fresh.receivedAlert, "byte \(index)")
            if index >= 5 { #expect(fresh.alert == .badRecordMAC, "byte \(index)") }
        }
    }

    /// The stages cross isolation (a connection's reader and writer tasks): checked `Sendable`, which this states at
    /// compile time.
    @Test func stagesAreSendable() {
        func isSendable<T: Sendable & ~Copyable>(_: T.Type) -> Bool { true }
        #expect(isSendable(TLSRecordSealer.self) && isSendable(TLSRecordOpener.self))
    }

    /// The opener fed a byte more each call (what it hasn't consumed, plus the next byte): every record, a KeyUpdate
    /// and close_notify among them, opened once it's whole and not before, with nothing re-scanned per byte (a
    /// quadratic re-scan of the kept record would pass the time limit).
    @Test(.timeLimit(.minutes(1)), arguments: TLSCipherSuite.allCases)
    func openerTrickled(suite: TLSCipherSuite) throws {
        let secret = TLSSecret([UInt8](repeating: 9, count: suite.hashByteCount).span.bytes, suite: suite)
        var sealer = TLSRecordSealer(secret: secret)
        var rng = SplitMix64(seed: 0x7472_6963 &+ UInt64(suite.rawValue))
        let message = rng.bytes(40_000)
        var wire: [UInt8] = []
        _ = try sealer.transform(message.span.bytes.extracting(0..<100), appending: &wire, flush: .flush)
        try sealer.updateKeys()
        _ = try sealer.transform(message.span.bytes.extracting(100...), appending: &wire, flush: .flush)
        sealer.send(.closeNotify)
        _ = try sealer.transform(RawSpan(), appending: &wire, flush: .none)
        // Where each record ends: a 5-byte header whose last two bytes are the length.
        var recordEnds: Set<Int> = []
        var at = 0
        while at < wire.count {
            at += 5 + Int(wire[at + 3]) << 8 + Int(wire[at + 4])
            recordEnds.insert(at)
        }
        #expect(at == wire.count && recordEnds.count >= 5)

        var opener = TLSRecordOpener(secret: secret)
        var plaintext: [UInt8] = []
        var consumed = 0
        var status = TransformStatus.needsInput
        for end in 1...wire.count {
            let before = plaintext.count
            let progress = try opener.transform(wire.span.bytes.extracting(consumed..<end), appending: &plaintext, flush: .none)
            consumed += progress.consumed
            status = progress.status
            if plaintext.count != before {
                #expect(recordEnds.contains(end), "plaintext released at \(end), inside a record")
            }
            if status == .finished { break }
            #expect(status == .needsInput)
        }
        #expect(plaintext == message)
        #expect(status == .finished && consumed == wire.count && opener.isClosed && opener.alert == .closeNotify)
    }

    /// Sealing on several lanes gives the same stream as one: record order, sequence numbers, and key updates.
    @Test(arguments: [nil, 7] as [UInt64?])
    func parallelSealingMatchesSerial(recordLimit: UInt64?) throws {
        let secret = TLSSecret([UInt8](repeating: 9, count: 32).span.bytes, suite: .aes128GCMSHA256)
        var rng = SplitMix64(seed: 17)
        // 20 full records and a partial one, in pieces that end mid-record, then a flush.
        let message = rng.bytes(20 * TLSRecord.maximumPlaintext + 1_000)
        func seal(lanes: Int) throws -> [UInt8] {
            var sealer = TLSRecordSealer(secret: secret, recordLimit: recordLimit)
            sealer.sealingLanes = lanes
            var wire: [UInt8] = []
            let bytes = message.span.bytes
            for range in [0..<5_000, 5_000..<(12 * TLSRecord.maximumPlaintext + 3), (12 * TLSRecord.maximumPlaintext + 3)..<message.count] {
                _ = try sealer.transform(bytes.extracting(range), appending: &wire, flush: range.upperBound == message.count ? .flush : .none, growth: 1 << 20)
            }
            return wire
        }
        let serial = try seal(lanes: 1)
        #expect(try seal(lanes: 4) == serial)
        var opener = TLSRecordOpener(secret: secret)
        var plaintext: [UInt8] = []
        _ = try opener.transform(serial.span.bytes, appending: &plaintext, flush: .none)
        #expect(plaintext == message)
    }

    /// The buffers come when something waits in them, and go when it doesn't: the records are the same as without that.
    @Test func buffersOnDemand() throws {
        let secret = TLSSecret([UInt8](repeating: 9, count: 32).span.bytes, suite: .aes128GCMSHA256), message = SampleBytes.random(50_000)
        /// Seals pieces with little room in the output, flushing some, between KeyUpdates, padding, and an alert.
        func seal(releasing: Bool) throws -> [UInt8] {
            var sealer = TLSRecordSealer(secret: secret, recordLimit: 4), wire: [UInt8] = [], offset = 0, round = 0
            func deliver(_ input: RawSpan, _ flush: TransformFlush) throws {
                var consumed = 0
                while true {
                    var progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
                    try wire.append(writingUpTo: 700 + round * 3000) { output throws(BytesError) in
                        progress = try sealer.transform(input.extracting(droppingFirst: consumed), into: &output, flush: flush)
                    }
                    consumed += progress.consumed
                    // (With records still waiting: nothing is lost.)
                    if releasing { sealer.releaseMemory() }
                    guard progress.status == .needsOutput else { return }
                }
            }
            #expect(sealer.bufferByteCount == 0)
            while offset < message.count {
                let count = min([1, 700, 20_000, 16_384, 5][round % 5], message.count - offset)
                sealer.padding = round % 3 == 0 ? 100 : 0
                try deliver(message.span.bytes.extracting(offset..<(offset + count)), round % 2 == 0 ? .none : .flush)
                if round == 2 { try sealer.updateKeys(requestingPeerUpdate: true) }
                offset += count
                round += 1
            }
            sealer.send(.closeNotify)
            #expect(sealer.bufferByteCount > 0)
            try deliver(RawSpan(), .finish)
            #expect((sealer.bufferByteCount == 0) == releasing)
            return wire
        }
        let wire = try seal(releasing: true)
        #expect(try seal(releasing: false) == wire)
        var opener = TLSRecordOpener(secret: secret), plaintext: [UInt8] = []
        _ = try opener.transform(wire.span.bytes, appending: &plaintext, flush: .none)
        #expect(plaintext == message && opener.isClosed)
    }

    /// Messages with enough room for their records need no buffer.
    @Test func noBuffersWithRoom() throws {
        var sealer = TLSRecordSealer(secret: TLSSecret([UInt8](repeating: 9, count: 32).span.bytes, suite: .aes128GCMSHA256)), wire: [UInt8] = []
        for count in [0, 1, 1000, 40_000] {
            _ = try sealer.transform(SampleBytes.random(count).span.bytes, appending: &wire, flush: .flush, growth: 1 << 16)
        }
        #expect(sealer.bufferByteCount == 0)
    }

    @Test func keyUpdates() throws {
        let suite = TLSCipherSuite.aes128GCMSHA256
        let secret = TLSSecret([UInt8](repeating: 3, count: 32).span.bytes, suite: suite)
        // A limit of 3 records per key: the sealer updates its keys itself, sending a KeyUpdate, and the opener follows.
        var sealer = TLSRecordSealer(secret: secret, recordLimit: 3)
        var opener = TLSRecordOpener(secret: secret)
        var wire: [UInt8] = []
        var sent: [UInt8] = []
        for index in 0..<10 {
            let piece = [UInt8](repeating: UInt8(index), count: 100)
            sent += piece
            _ = try sealer.transform(piece.span.bytes, appending: &wire, flush: .flush)
        }
        #expect(sealer.sequence < 3)
        var received: [UInt8] = []
        _ = try opener.transform(wire.span.bytes, appending: &received, flush: .none)
        #expect(received == sent)
        #expect(opener.trafficSecret?.array == sealer.trafficSecret?.array)

        // Requested by the peer: the opener reports it, and the sealer updates on request.
        var requester = TLSRecordSealer(secret: secret)
        try requester.updateKeys(requestingPeerUpdate: true)
        var update: [UInt8] = []
        _ = try requester.transform(RawSpan(), appending: &update, flush: .none)
        var follower = TLSRecordOpener(secret: secret)
        var nothing: [UInt8] = []
        _ = try follower.transform(update.span.bytes, appending: &nothing, flush: .none)
        #expect(follower.takePeerKeyUpdateRequest() && !follower.peerRequestedKeyUpdate)

        // Without the secret, the keys can't follow: unexpected_message.
        var keysOnly = TLSRecordOpener(keys: TLSTrafficKeys(secret: secret))
        #expect(throws: BytesError.self) { _ = try keysOnly.transform(update.span.bytes, appending: &nothing, flush: .none) }
        #expect(keysOnly.alert == .unexpectedMessage)
    }

    @Test func malformedRecords() throws {
        let secret = TLSSecret([UInt8](repeating: 5, count: 32).span.bytes, suite: .chaCha20Poly1305SHA256)
        func open(_ records: [UInt8]) -> TLSAlert? {
            var opener = TLSRecordOpener(secret: secret)
            var output: [UInt8] = []
            _ = try? opener.transform(records.span.bytes, appending: &output, flush: .finish)
            return opener.alert
        }
        var protection = TLSRecordProtection(secret: secret)
        // Padding is stripped; a record of only zeros has no content type.
        var padded = TLSRecordOpener(secret: secret)
        var output: [UInt8] = []
        // A local first: `.span` of a throwing call's temporary crashes LLVM's verifier at -Onone (swift-bugs #28).
        let paddedRecord = try sealRecord(&protection, [1, 2, 3], type: .applicationData, padding: 50)
        _ = try padded.transform(paddedRecord.span.bytes, appending: &output, flush: .none)
        #expect(output == [1, 2, 3])

        // An over-long record: record_overflow.
        #expect(open([23, 3, 3, 0x41, 0x01] + [UInt8](repeating: 0, count: 16_641)) == .recordOverflow)
        // A protected record must be application_data outside: unexpected_message.
        #expect(open([22, 3, 3, 0, 20] + [UInt8](repeating: 0, count: 20)) == .unexpectedMessage)
        // Too short for a tag: bad_record_mac.
        #expect(open([23, 3, 3, 0, 4, 1, 2, 3, 4]) == .badRecordMAC)
        // An alert of the wrong length: decode_error.
        var fresh = TLSRecordProtection(secret: secret)
        #expect(try open(sealRecord(&fresh, [1, 0, 0], type: .alert)) == .decodeError)
        // A zero-length handshake record: unexpected_message.
        fresh = TLSRecordProtection(secret: secret)
        #expect(try open(sealRecord(&fresh, [], type: .handshake)) == .unexpectedMessage)
        // A record cut short at the end of the stream.
        fresh = TLSRecordProtection(secret: secret)
        let whole = try sealRecord(&fresh, [9, 9, 9], type: .applicationData)
        #expect(open(Array(whole.dropLast())) == .decodeError)
        // A fatal alert from the peer is reported as received.
        fresh = TLSRecordProtection(secret: secret)
        let fatal = try sealRecord(&fresh, [2, TLSAlert.handshakeFailure.rawValue], type: .alert)
        var opener = TLSRecordOpener(secret: secret)
        var ignored: [UInt8] = []
        #expect(throws: BytesError.self) { _ = try opener.transform(fatal.span.bytes, appending: &ignored, flush: .none) }
        #expect(opener.alert == .handshakeFailure && opener.receivedAlert)
        // Change cipher spec, tolerated only when asked.
        let ccs: [UInt8] = [20, 3, 3, 0, 1, 1]
        #expect(open(ccs) == .unexpectedMessage)
        var tolerant = TLSRecordOpener(secret: secret)
        tolerant.allowsChangeCipherSpec = true
        _ = try tolerant.transform(ccs.span.bytes, appending: &ignored, flush: .finish)
    }

    /// Post-handshake messages split across records (RFC 8446, 5.1): kept until the rest arrives, whatever the split,
    /// and whether the input arrives at once or a byte at a time; nothing else may come between the parts.
    @Test func handshakeMessagesAcrossRecords() throws {
        let secret = TLSSecret([UInt8](repeating: 7, count: 32).span.bytes, suite: .aes128GCMSHA256)
        let ticket: [UInt8] = [4, 0, 0, 37] + (0..<37).map { UInt8($0) } // NewSessionTicket, any body.
        let keyUpdate: [UInt8] = [24, 0, 0, 1, 1] // update_requested.
        let message: [UInt8] = Array("after".utf8)

        /// Opens `wire`, all at once or a byte more each call: the application data, the alert, and whether the peer
        /// asked for a key update.
        func open(_ wire: [UInt8], trickled: Bool = false, flush: TransformFlush = .finish) -> (data: [UInt8], alert: TLSAlert?, keyUpdateRequested: Bool) {
            var opener = TLSRecordOpener(secret: secret)
            var data: [UInt8] = []
            do {
                if trickled {
                    var consumed = 0
                    for end in 1...wire.count {
                        let progress = try opener.transform(wire.span.bytes.extracting(consumed..<end), appending: &data, flush: end == wire.count ? flush : .none)
                        consumed += progress.consumed
                    }
                } else {
                    _ = try opener.transform(wire.span.bytes, appending: &data, flush: flush)
                }
            } catch {
                return (data, opener.alert, opener.peerRequestedKeyUpdate)
            }
            return (data, nil, opener.peerRequestedKeyUpdate)
        }
        /// Records of `parts` (handshake unless given), then application data, all under `secret`'s keys.
        func records(_ parts: [[UInt8]], then type: TLSContentType = .applicationData, updatingAfterLast: Bool = false) throws -> [UInt8] {
            var protection = TLSRecordProtection(secret: secret)
            var wire: [UInt8] = []
            for part in parts {
                wire += try sealRecord(&protection, part, type: .handshake)
            }
            if updatingAfterLast { protection.update() }
            wire += try sealRecord(&protection, type == .alert ? [1, 0] : message, type: type)
            return wire
        }

        // A NewSessionTicket split at every byte, in two records and in three; at once and trickled.
        for cut in 1..<ticket.count {
            let wire = try records([Array(ticket[..<cut]), Array(ticket[cut...])])
            #expect(open(wire).data == message, "cut at \(cut)")
            #expect(open(wire, trickled: true).data == message, "cut at \(cut), trickled")
            if cut + 1 < ticket.count {
                let three = try records([Array(ticket[..<cut]), Array(ticket[cut..<(cut + 1)]), Array(ticket[(cut + 1)...]) + ticket])
                #expect(open(three).data == message, "cut at \(cut) and \(cut + 1)")
            }
        }
        // A KeyUpdate split at every byte (it ends its record, so the keys change after it), after a whole ticket too.
        for cut in 1..<keyUpdate.count {
            let wire = try records([ticket + Array(keyUpdate[..<cut]), Array(keyUpdate[cut...])], updatingAfterLast: true)
            let result = open(wire)
            #expect(result.data == message && result.alert == nil && result.keyUpdateRequested, "cut at \(cut)")
            // A message after the KeyUpdate in its record would span the key change: unexpected_message (RFC 8446, 5.1).
            let after = try records([Array(keyUpdate[..<cut]), Array(keyUpdate[cut...]) + ticket], updatingAfterLast: true)
            #expect(open(after).alert == .unexpectedMessage, "cut at \(cut), then a ticket")
        }
        // A type nothing accepts is refused from its first byte: a certificate_request (13) whose header claims the
        // carry's whole cap, in a record of its own, isn't buffered first.
        try #expect(open(records([[13]])).alert == .unexpectedMessage)
        // Beyond the cap too: the type is refused before the length is (decode_error when it was buffered first).
        try #expect(open(records([[13, 0x04, 0x00, 0x00]])).alert == .unexpectedMessage)
        // A KeyUpdate of any length but 1: decode_error from its header.
        try #expect(open(records([[24, 0, 0, 2]])).alert == .decodeError)
        // A split message followed by anything but its rest: unexpected_message (application data, an alert).
        for cut in [1, 4, 20] {
            try #expect(open(records([Array(ticket[..<cut])])).alert == .unexpectedMessage)
            try #expect(open(records([Array(ticket[..<cut])], then: .alert)).alert == .unexpectedMessage)
            // The stream ending inside it: decode_error.
            var protection = TLSRecordProtection(secret: secret)
            let unfinished = try sealRecord(&protection, Array(ticket[..<cut]), type: .handshake)
            #expect(open(unfinished).alert == .decodeError)
            #expect(open(unfinished, flush: .none).alert == nil)
            // A change_cipher_spec record while one is unfinished: decode_error, even where they're tolerated.
            var tolerant = TLSRecordOpener(secret: secret)
            tolerant.allowsChangeCipherSpec = true
            var ignored: [UInt8] = []
            let withCCS = unfinished + [20, 3, 3, 0, 1, 1]
            #expect(throws: BytesError.self) { _ = try tolerant.transform(withCCS.span.bytes, appending: &ignored, flush: .none) }
            #expect(tolerant.alert == .decodeError)
            // Reset drops it.
            var reset = TLSRecordOpener(secret: secret)
            _ = try reset.transform(unfinished.span.bytes, appending: &ignored, flush: .none)
            reset.reset()
            _ = try reset.transform(RawSpan(), appending: &ignored, flush: .finish)
        }

        // The largest message kept, 2^18 bytes with its header, in 17 records; one byte longer is refused.
        let limit = TLSRecordOpener.maximumHandshakeMessageByteCount
        func largeTicket(_ total: Int) -> [UInt8] {
            let length = total - 4
            return [4, UInt8(length >> 16), UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)]
                + [UInt8](repeating: 0x5A, count: length)
        }
        func chunks(_ bytes: [UInt8]) -> [[UInt8]] {
            stride(from: 0, to: bytes.count, by: TLSRecord.maximumPlaintext).map { Array(bytes[$0..<min($0 + TLSRecord.maximumPlaintext, bytes.count)]) }
        }
        try #expect(open(records(chunks(largeTicket(limit)))).data == message)
        try #expect(open(records(chunks(largeTicket(limit + 1)))).alert == .decodeError)
    }

    /// The keys without a handshake, as the benchmarks and SocketStream use them, are the empty transcript's.
    @Test func applicationKeysWithoutAHandshake() {
        let shared = [UInt8](repeating: 3, count: 32)
        for suite in TLSCipherSuite.allCases {
            let (client, server) = TLSKeySchedule.applicationKeys(sharedSecret: shared.span.bytes, suite: suite)
            #expect(client.suite == suite && client.key.array != server.key.array)
        }
    }

    /// `expandLabel` against HKDF-Expand over an HkdfLabel built byte by byte: labels of 0, 1, 9, 10 (past a small
    /// string), 12, and 249 bytes (the longest), contexts of 0 to 255 bytes, outputs of several lengths, both hashes.
    @Test func expandLabelMatchesHkdfLabel() {
        let labels: [StaticString] = [
            "", "k", "traffic u", "traffic up", "c hs traffic",
            "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0",
        ]
        var rng = SplitMix64(seed: 0x7135)
        for suite in [TLSCipherSuite.aes128GCMSHA256, .aes256GCMSHA384] {
            let secret = TLSSecret(rng.bytes(suite.hashByteCount).span.bytes, suite: suite)
            for label in labels {
                let labelBytes = label.withUTF8Buffer { Array($0) }
                for contextLength in [0, 32, 48, 255] {
                    let context = rng.bytes(contextLength)
                    for outputLength in [0, 12, 32, 48, 300] {
                        var ours = [UInt8](repeating: 0, count: outputLength)
                        do {
                            var raw = ours.mutableBytes
                            secret.expandLabel(label, context: context.span.bytes, into: &raw)
                        }
                        let info = [UInt8(outputLength >> 8), UInt8(outputLength & 0xFF), UInt8(6 + labelBytes.count)]
                            + Array("tls13 ".utf8) + labelBytes + [UInt8(contextLength)] + context
                        var expected = [UInt8](repeating: 0, count: outputLength)
                        var raw = expected.mutableBytes
                        if suite == .aes256GCMSHA384 {
                            HKDF<SHA384>.expand(pseudorandomKey: secret.bytes, info: info.span.bytes, into: &raw)
                        } else {
                            HKDF<SHA256>.expand(pseudorandomKey: secret.bytes, info: info.span.bytes, into: &raw)
                        }
                        #expect(ours == expected, "\(suite), \(labelBytes.count)-byte label, \(contextLength)-byte context, \(outputLength) bytes")
                    }
                }
            }
        }
    }
}
