import Bytes
import BytesCrypto
import BytesTestSupport
import Testing

// TLS 1.2's PRF against published and OpenSSL's outputs, and its record protection's rules. (That the keys, nonces, and
// additional data are other implementations' too, only a connection to one shows: `LiveServerTests` in BytesTLSTests.)

@Suite struct TLS12Tests {
    /// The well-known vector for SHA-256 (IETF TLS list, 2008); for SHA-384, `openssl kdf -kdfopt digest:SHA384 … TLS1-PRF`.
    @Test(arguments: [
        (.aes128GCMSHA256, "9bbe436ba940f017b17652849a71db35", "a0ba9f936cda311827a6f796ffd5198c", """
        e3f229ba727be17b8d122620557cd453c2aab21d07c3d495329b52d4e61edb5a6b301791e90d35c9c9a46b4e14baf9af0fa022f7077def17abfd\
        3797c0564bab4fbc91666e9def9b97fce34f796789baa48082d122ee42c5a72e5a5110fff70187347b66
        """),
        (.aes256GCMSHA384, "b80b733d6ceefcdc71566ea48e5567df", "cd665cf6a8447dd6ff8b27555edb7465", """
        7b0c18e9ced410ed1804f2cfa34a336a1c14dffb4900bb5fd7942107e81c83cde9ca0faa60be9fe34f82b1233c9146a0e534cb400fed2700884f9dc2\
        36f80edd8bfa961144c9e8d792eca722a7b32fc3d416d473ebc2c5fd4abfdad05d9184259b5bf8cd4d90fa0d31e2dec479e4f1a26066f2eea9a69236\
        a3e52655c9e9aee691c8f3a26854308d5eaa3be85e0990703d73e56f
        """),
    ] as [(TLSCipherSuite, String, String, String)])
    func prf(suite: TLSCipherSuite, secret: String, seed: String, expected: String) {
        let expected = hex(expected), secret = hex(secret), seed = hex(seed)
        for count in [0, 1, 12, 31, 32, 33, 48, 49, 96, expected.count] {
            for split in [0, 5, seed.count] {
                var output = [UInt8](repeating: 0, count: count)
                var span = output.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                TLS12PRF.derive(secret.span.bytes, "test label", seed.span.bytes.extracting(first: split), seed.span.bytes.extracting(droppingFirst: split),
                                suite: suite, into: &raw)
                #expect(output == Array(expected.prefix(count)), "\(count) bytes")
            }
        }
    }

    private static func protection(_ suite: TLS12CipherSuite, recordLimit: UInt64? = nil) -> TLS12RecordProtection {
        let random = InlineArray<32, UInt8>(repeating: 7)
        let secret = TLS12MasterSecret(sharedSecret: [1, 2, 3].span.bytes, clientRandom: random, serverRandom: random, suite: suite)
        return TLS12RecordProtection(keys: secret.keys(clientRandom: random, serverRandom: random).client, recordLimit: recordLimit)
    }

    private static func seal(_ protection: inout TLS12RecordProtection, _ content: [UInt8], _ type: TLSContentType = .applicationData) throws(TLSAlert) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: protection.size(content: content.count))
        var span = record.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        let count = try protection.seal(content.span.bytes, type: type, into: &raw)
        #expect(count == record.count)
        return record
    }

    /// The records in `bytes` opened in a buffer of `room`: the data, and what's left of `bytes`.
    private static func open(_ opener: inout TLS12RecordOpener, _ bytes: inout [UInt8], room: Int = 20_000) throws(TLSAlert) -> [UInt8] {
        var failure: TLSAlert?
        let data = [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
            var output = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
            do throws(TLSAlert) {
                let progress = try opener.open(bytes.span.bytes, into: &output)
                #expect(progress.produced == output.byteCount)
                bytes.removeFirst(progress.consumed)
            } catch {
                failure = error
            }
            count = output.finalize(for: UnsafeMutableRawBufferPointer(buffer))
        }
        if let failure { throw failure }
        return data
    }

    @Test(arguments: TLS12CipherSuite.allCases) func records(suite: TLS12CipherSuite) throws {
        var sealing = Self.protection(suite), opener = TLS12RecordOpener(protection: Self.protection(suite))
        let overhead = suite.protection == .chaCha20Poly1305SHA256 ? 16 : 24
        for (index, count) in [0, 1, 15, 16, 17, 4_096, 16_383, 16_384].enumerated() {
            let content = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ index) }
            var record = try Self.seal(&sealing, content)
            #expect(Array(record.prefix(5)) == [23, 3, 3, UInt8((count + overhead) >> 8), UInt8(truncatingIfNeeded: count + overhead)])
            // AES-GCM's explicit nonce is the sequence number.
            if overhead == 24 { #expect(Array(record[5..<13]) == [0, 0, 0, 0, 0, 0, 0, UInt8(index)]) }
            // Not without room for it, nor before it's all there.
            var cut = Array(record.dropLast())
            #expect(try Self.open(&opener, &cut).isEmpty && cut.count == record.count - 1)
            if count > 0 { #expect(try Self.open(&opener, &record, room: count - 1).isEmpty && !record.isEmpty) }
            #expect(try Self.open(&opener, &record, room: max(count, 1)) == content)
            #expect(record.isEmpty)
        }
    }

    /// Every byte of a record changed, a record repeated, left out, or under another type.
    @Test(arguments: [TLS12CipherSuite.ecdheRSAWithAES128GCMSHA256, .ecdheRSAWithChaCha20Poly1305SHA256]) func forgeries(suite: TLS12CipherSuite) throws {
        var sealing = Self.protection(suite)
        let first = try Self.seal(&sealing, [1, 2, 3]), second = try Self.seal(&sealing, [4])
        func outcome(_ bytes: [UInt8]) -> TLSAlert? {
            var opener = TLS12RecordOpener(protection: Self.protection(suite)), bytes = bytes
            do throws(TLSAlert) {
                let data = try Self.open(&opener, &bytes)
                #expect(data == [1, 2, 3, 4] || !bytes.isEmpty)
                return nil
            } catch {
                #expect(opener.receivedAlert == false)
                return error
            }
        }
        #expect(outcome(first + second) == nil)
        for index in first.indices {
            var changed = first
            changed[index] ^= 1
            // A longer record is waited for; everything else fails.
            let expected: TLSAlert? = switch index {
            case 0, 1, 2: index == 0 ? .badRecordMAC : .protocolVersion
            case 3: changed.count < 5 + 256 ? nil : .badRecordMAC
            default: .badRecordMAC
            }
            let alert = outcome(changed)
            #expect(alert == expected || (index == 4 && alert == nil), "byte \(index)")
        }
        #expect(outcome(second) == .badRecordMAC)
        #expect(outcome(first + first) == .badRecordMAC)
        for (bytes, alert) in [
            ([20, 3, 3, 0, 1, 1], .unexpectedMessage), ([24, 3], .unexpectedMessage), ([23, 3, 1, 0, 40], .protocolVersion),
            ([23, 3, 3, 0, 15], .badRecordMAC), ([23, 3, 3, 0x40, 0x19], .recordOverflow),
        ] as [([UInt8], TLSAlert)] {
            #expect(outcome(bytes) == alert, "\(bytes)")
        }
    }

    @Test func messagesAfterTheHandshake() throws {
        let suite = TLS12CipherSuite.ecdheECDSAWithAES256GCMSHA384
        func outcome(_ records: [([UInt8], TLSContentType)]) throws -> (data: [UInt8], error: TLSAlert?, isPeers: Bool, asked: Bool, isClosed: Bool) {
            var sealing = Self.protection(suite), opener = TLS12RecordOpener(protection: Self.protection(suite))
            var bytes: [UInt8] = []
            for (content, type) in records {
                bytes += try Self.seal(&sealing, content, type)
            }
            do throws(TLSAlert) {
                let data = try Self.open(&opener, &bytes)
                return (data, nil, false, opener.takeHelloRequest(), opener.isClosed)
            } catch {
                return ([], error, opener.receivedAlert, false, opener.isClosed)
            }
        }
        let request = try outcome([([1], .applicationData), ([0, 0, 0, 0], .handshake), ([2], .applicationData)])
        #expect(request == ([1, 2], nil, false, true, false))
        #expect(try outcome([([1], .applicationData), ([1, 0], .alert), ([2], .applicationData)]) == ([1], nil, false, false, true))
        #expect(try outcome([([2, 40], .alert)]) == ([], .handshakeFailure, true, false, false))
        // Warnings: a few.
        #expect(try outcome(Array(repeating: ([1, 112], .alert), count: 8) + [([5], .applicationData)]) == ([5], nil, false, false, false))
        #expect(try outcome(Array(repeating: ([1, 112], .alert), count: 9)).error == .unexpectedMessage)
        for (content, type, alert) in [
            ([2], .alert, .decodeError), ([], .alert, .decodeError), ([3, 40], .alert, .illegalParameter), ([2, 99], .alert, .illegalParameter),
            ([], .handshake, .unexpectedMessage), ([0, 0, 0], .handshake, .unexpectedMessage), ([0, 0, 0, 1], .handshake, .decodeError),
            ([4, 0, 0, 0], .handshake, .unexpectedMessage), ([0, 0, 0, 0, 0, 0, 0, 0], .handshake, .unexpectedMessage),
        ] as [([UInt8], TLSContentType, TLSAlert)] {
            let end = try outcome([(content, type)])
            #expect(end.error == alert && !end.isPeers, "\(content)")
        }
    }

    /// A key at its limit seals nothing more.
    @Test func recordLimit() throws {
        var sealing = Self.protection(.ecdheRSAWithAES128GCMSHA256, recordLimit: 2)
        _ = try Self.seal(&sealing, [1])
        _ = try Self.seal(&sealing, [2])
        #expect(throws: TLSAlert.internalError) { _ = try Self.seal(&sealing, [3]) }
    }
}
