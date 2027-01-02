import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// The connection over records: RFC 8448's traces byte for byte, then the tests' server: records cut everywhere,
// change_cipher_spec, alerts, closing, key updates, and data both ways.

private func configuration() -> TLSClientConfiguration {
    TLSClientConfiguration(serverName: "example.com", applicationProtocols: [Array("http/1.1".utf8)])
}

extension TLSClientConnection {
    /// Everything there is to write, `plaintext` included.
    mutating func written(_ plaintext: [UInt8] = [], room: Int = 40_000) throws(TLSClientError) -> [UInt8] {
        var written: [UInt8] = []
        var offset = 0
        while true {
            var progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
            var failure: TLSClientError?
            written += [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
                var output = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
                do throws(TLSClientError) {
                    progress = try write(plaintext.span.bytes.extracting(droppingFirst: offset), into: &output)
                } catch {
                    failure = error
                }
                count = output.finalize(for: UnsafeMutableRawBufferPointer(buffer))
            }
            if let failure { throw failure }
            offset += progress.consumed
            if progress.status != .needsOutput { return written }
        }
    }

    /// Takes `input` and returns the application data; what isn't consumed stays in `input`.
    mutating func received(_ input: inout [UInt8], room: Int = 40_000) throws(TLSClientError) -> [UInt8] {
        var progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
        var failure: TLSClientError?
        let data = [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
            var output = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
            do throws(TLSClientError) { progress = try receive(input.span.bytes, into: &output) } catch { failure = error }
            count = output.finalize(for: UnsafeMutableRawBufferPointer(buffer))
        }
        if let failure { throw failure }
        #expect(progress.produced == data.count)
        input.removeFirst(progress.consumed)
        return data
    }

    /// Takes all of `bytes`, `size` at a time, accepting the certificate, and returns the application data.
    mutating func take(_ bytes: [UInt8], by size: Int = .max) throws(TLSClientError) -> [UInt8] {
        var data: [UInt8] = [], waiting: [UInt8] = []
        var rest = bytes[...]
        while !rest.isEmpty {
            waiting += rest.prefix(size)
            rest = rest.dropFirst(size)
            data += try received(&waiting)
            if status == .certificateDecision {
                try acceptCertificate()
                data += try received(&waiting)
            }
        }
        #expect(waiting.isEmpty || status != .connected || waiting.count < 5 + 16_640)
        return data
    }
}

/// The server's end of a connection: its flight in records, then data both ways.
private struct Peer {
    var server: TestServer
    var reading: TestRecords?
    var writing: TestRecords?

    /// The server's answer to a ClientHello record: ServerHello and its flight, with a change_cipher_spec between.
    mutating func answer(_ records: [UInt8], perRecord: Int? = nil) throws -> [UInt8] {
        let hello = try server.serverHello(for: Self.hello(records))
        var bytes = TestRecords.plain(.handshake, hello) + TestRecords.plain(.changeCipherSpec, [1])
        var sealing = TestRecords(server.serverHandshake!)
        let flight = Array(server.flight().joined())
        let size = perRecord ?? flight.count
        for start in stride(from: 0, to: flight.count, by: size) {
            bytes += sealing.seal(Array(flight[start..<min(start + size, flight.count)]), .handshake)
        }
        (reading, writing) = (TestRecords(server.clientApplication!), TestRecords(server.serverApplication!))
        return bytes
    }

    /// The ClientHello in the last handshake record of `records`.
    static func hello(_ records: [UInt8]) -> [UInt8] {
        var rest = records[...]
        if rest.first == TLSContentType.changeCipherSpec.rawValue { rest = rest.dropFirst(6) }
        #expect(rest.first == TLSContentType.handshake.rawValue)
        return Array(rest.dropFirst(5))
    }

    /// Checks the client's change_cipher_spec and Finished at the start of `bytes`, and removes them.
    mutating func finish(_ bytes: inout [UInt8], changeCipherSpec: Bool = true) throws {
        if changeCipherSpec {
            #expect(bytes.starts(with: [20, 3, 3, 0, 1, 1]))
            bytes.removeFirst(6)
        }
        var opening = TestRecords(server.clientHandshake!)
        let (type, flight) = try opening.open(&bytes)
        #expect(type == .handshake)
        #expect(server.accepts(flight))
    }
}

/// A connection made with `peer`.
private func connect(_ peer: inout Peer, recordLimit: UInt64? = nil) throws -> TLSClientConnection {
    var client = TLSClientConnection(TLSClientHandshake(configuration()), recordLimit: recordLimit)
    _ = try client.take(peer.answer(client.written()))
    var last = try client.written()
    try peer.finish(&last)
    #expect(last.isEmpty)
    #expect(client.status == .connected)
    return client
}

@Suite struct TLSClientConnectionTests {
    // MARK: RFC 8448

    /// Sections 3 (1-RTT), 5 (HelloRetryRequest), and 7 (compatibility mode): every byte the client sends is the trace's,
    /// and everything the server sends is taken, whole and a byte at a time.
    @Test(arguments: [3, 5, 7], [Int.max, 1]) func rfc8448(section: Int, size: Int) throws {
        let rfc = try RFC8448(section: section)
        let send = "send handshake record:", record = "complete record"
        let key = try X25519.PrivateKey(rawRepresentation: rfc.value("{client}  create an ephemeral x25519", "private key").span.bytes)
        let isRetry = section == 5
        let retryKey = try isRetry ? P256.PrivateKey(rawRepresentation: rfc.value("{client}  create an ephemeral P-256", "private key").span.bytes) : nil
        var client = TLSClientConnection(TLSClientHandshake(
            clientHello: rfc.value("{client}  construct a ClientHello", "ClientHello"), x25519: key,
            retryClientHello: isRetry ? rfc.value("{client}  construct a ClientHello", "ClientHello", occurrence: 2) : nil, retryP256: retryKey
        ))
        #expect(try client.written() == rfc.value("{client}  \(send)", record))
        var server = 1
        if isRetry {
            _ = try client.take(rfc.value("{server}  \(send)", record), by: size)
            #expect(try client.written() == rfc.value("{client}  \(send)", record, occurrence: 2))
            server += 1
        }
        _ = try client.take(rfc.value("{server}  \(send)", record, occurrence: server), by: size)
        if section == 7 { _ = try client.take(rfc.value("{server}  send change_cipher_spec", record), by: size) }
        _ = try client.take(rfc.value("{server}  \(send)", record, occurrence: server + 1), by: size)
        #expect(client.status == .connected)
        #expect(client.cipherSuite == .aes128GCMSHA256)
        let changeCipherSpec = section == 7 ? rfc.value("{client}  send change_cipher_spec", record) : []
        #expect(try client.written() == changeCipherSpec + rfc.value("{client}  \(send)", record, occurrence: isRetry ? 3 : 2))
        #expect(client.secret(.application, .client)?.array == rfc.value("{server}  derive secret \"tls13 c ap traffic", "expanded"))
        if section == 3 {
            // A ticket, then data both ways.
            #expect(try client.take(rfc.value("{server}  \(send)", record, occurrence: 3), by: size).isEmpty)
            #expect(try client.written(rfc.value("{client}  send application_data", "payload")) == rfc.value("{client}  send application_data", record))
            #expect(try client.take(rfc.value("{server}  send application_data", record), by: size) == rfc.value("{server}  send application_data", "payload"))
        }
        client.close()
        #expect(try client.written() == rfc.value("{client}  send alert", record))
        #expect(client.status == .connected)
        #expect(try client.take(rfc.value("{server}  send alert", record), by: size).isEmpty)
        #expect(client.status == .peerClosed)
        try client.receiveEnd()
    }

    /// Section 6: the server asks for a certificate. This client has none, so its own flight isn't the trace's, but
    /// everything up to it is: the application secrets come from the same transcript.
    @Test func rfc8448ClientAuthentication() throws {
        let rfc = try RFC8448(section: 6)
        let key = try X25519.PrivateKey(rawRepresentation: rfc.value("{client}  create an ephemeral x25519", "private key").span.bytes)
        var client = TLSClientConnection(TLSClientHandshake(clientHello: rfc.value("{client}  construct a ClientHello", "ClientHello"), x25519: key))
        _ = try client.written()
        for occurrence in 1...2 {
            _ = try client.take(rfc.value("{server}  send handshake record:", "complete record", occurrence: occurrence))
        }
        #expect(client.status == .connected)
        for (sender, label) in [(TLSSender.client, "c"), (.server, "s")] {
            #expect(client.secret(.application, sender)?.array == rfc.value("{server}  derive secret \"tls13 \(label) ap traffic", "expanded"))
        }
    }

    // MARK: Records

    @Test(arguments: TLSCipherSuite.allCases) func dataBothWays(suite: TLSCipherSuite) throws {
        var options = TestServer.Options()
        (options.suite, options.applicationProtocol) = (suite, "http/1.1")
        var peer = Peer(server: TestServer(options))
        var client = try connect(&peer)
        #expect(client.applicationProtocol == Array("http/1.1".utf8))
        for count in [0, 1, 100, 16_384, 16_385, 100_000] {
            let data = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) }
            var bytes = try client.written(data), opened: [UInt8] = []
            while !bytes.isEmpty {
                let (type, content) = try peer.reading!.open(&bytes)
                #expect(type == .applicationData)
                opened += content
            }
            #expect(opened == data)
            // Back, in records of odd sizes with padding, delivered in odd pieces.
            var records: [UInt8] = []
            for start in stride(from: 0, to: count, by: 9_999) {
                records += peer.writing!.seal(Array(data[start..<min(start + 9_999, count)]), padding: start % 7)
            }
            #expect(try client.take(records, by: 12_345) == data)
        }
    }

    /// Finished and the first request go out together, however little room there is.
    @Test(arguments: [40_000, 100, 7, 1]) func firstWrite(room: Int) throws {
        var client = TLSClientConnection(configuration()), peer = Peer(server: TestServer())
        _ = try client.take(peer.answer(client.written(room: room)))
        #expect(client.hasPendingOutput == true)
        var bytes = try client.written(Array("GET / HTTP/1.1".utf8), room: room)
        #expect(client.hasPendingOutput == false)
        try peer.finish(&bytes)
        #expect(try peer.reading!.open(&bytes).content == Array("GET / HTTP/1.1".utf8))
        #expect(bytes.isEmpty)
    }

    /// Nothing is taken from the caller before the handshake is done.
    @Test func dataBeforeTheHandshake() {
        var client = TLSClientConnection(configuration())
        var consumed = -1
        withUnsafeTemporaryAllocation(byteCount: 1_000, alignment: 1) { buffer in
            var output = OutputRawSpan(buffer: buffer, initializedCount: 0)
            consumed = (try? client.write([1, 2, 3].span.bytes, into: &output).consumed) ?? -1
        }
        #expect(consumed == 0)
    }

    /// An eighth of each sweep, as in `TLSClientHandshakeTests`.
    @Test(arguments: [nil, 1, 50, 300] as [Int?]) func recordsCut(perRecord: Int?) throws { try Self.recordsCut(perRecord: perRecord, shard: 0) }
    @Test func truncated() throws { try Self.truncated(shard: 0) }
    @Test func recordBytesChanged() throws { try Self.recordBytesChanged(shard: 0) }
    static let shards = TLSClientHandshakeTests.shards

    /// The server's bytes split in two at every place, and a byte at a time; the flight in records of several sizes.
    static func recordsCut(perRecord: Int?, shard: Int) throws {
        var generator = SplitMix64(seed: 0x4EC0)
        func makeClient() -> TLSClientConnection {
            generator = SplitMix64(seed: 0x4EC0)
            return TLSClientConnection(TLSClientHandshake(configuration(), using: &generator))
        }
        var first = makeClient(), peer = Peer(server: TestServer())
        var bytes = try peer.answer(first.written(), perRecord: perRecord)
        bytes += peer.writing!.seal([UInt8]("hello".utf8))
        // (A byte a record: 500 records a run, so fewer of its cuts.)
        for cut in stride(from: shard, through: bytes.count, by: perRecord == 1 ? 101 * shards : shards) {
            var client = makeClient()
            var waiting = Array(bytes[..<cut])
            var data = try client.received(&waiting)
            if client.status == .certificateDecision { try client.acceptCertificate() }
            data += try client.received(&waiting)
            data += try client.take(waiting + bytes[cut...])
            #expect(data == Array("hello".utf8), "cut at \(cut)")
        }
        var trickled = makeClient()
        #expect(try trickled.take(bytes, by: 1) == Array("hello".utf8))
    }

    /// The stream cut at every length and then ended: never connected with everything, always `truncated`.
    static func truncated(shard: Int) throws {
        var peer = Peer(server: TestServer())
        var generator = SplitMix64(seed: 0x7C)
        var first = TLSClientConnection(TLSClientHandshake(configuration(), using: &generator))
        let bytes = try peer.answer(first.written()) + peer.writing!.seal([1, 2, 3])
        for count in stride(from: bytes.count - shard, through: 0, by: -shards) {
            generator = SplitMix64(seed: 0x7C)
            var client = TLSClientConnection(TLSClientHandshake(configuration(), using: &generator))
            let data = try client.take(Array(bytes[..<count]))
            #expect(data == (count == bytes.count ? [1, 2, 3] : []))
            #expect(throws: TLSClientError.truncated) { try client.receiveEnd() }
            #expect(client.status == .failed)
        }
    }

    /// Every byte of the server's records changed: an error, and an alert for it, never data.
    static func recordBytesChanged(shard: Int) throws {
        var peer = Peer(server: TestServer())
        var generator = SplitMix64(seed: 0xC4)
        var first = TLSClientConnection(TLSClientHandshake(configuration(), using: &generator))
        let bytes = try peer.answer(first.written()) + peer.writing!.seal([1, 2, 3])
        for index in stride(from: shard, to: bytes.count, by: shards) {
            // The legacy version of an unprotected record is ignored (RFC 8446, 5.1); a protected one's is authenticated.
            generator = SplitMix64(seed: 0xC4)
            var client = TLSClientConnection(TLSClientHandshake(configuration(), using: &generator))
            var changed = bytes
            changed[index] ^= 0x41
            do throws(TLSClientError) {
                let data = try client.take(changed)
                let isVersion = isPlainVersion(index, bytes)
                #expect(isVersion ? data == [1, 2, 3] : data.isEmpty, "byte \(index)")
                if !isVersion { #expect(throws: TLSClientError.truncated) { try client.receiveEnd() } }
            } catch {
                #expect(client.status == .failed)
                #expect(error.alertToSend == nil || client.hasPendingOutput, "byte \(index): \(error)")
            }
        }
    }

    private static func isPlainVersion(_ index: Int, _ bytes: [UInt8]) -> Bool {
        var start = 0
        while start < bytes.count {
            if index == start + 1 || index == start + 2 { return bytes[start] != TLSContentType.applicationData.rawValue }
            start += 5 + Int(bytes[start + 3]) << 8 + Int(bytes[start + 4])
        }
        return false
    }

    // MARK: change_cipher_spec

    /// Dropped from ServerHello's flight on until Finished, one byte of 1; an error anywhere or anyhow else.
    @Test func changeCipherSpec() throws {
        let good = TestRecords.plain(.changeCipherSpec, [1])
        var client = TLSClientConnection(configuration()), peer = Peer(server: TestServer())
        #expect(try client.take(good + good + peer.answer(client.written()) + peer.writing!.seal([5])) == [5])
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try client.take(good) }
        for bad in [[0], [2], [1, 1], []] as [[UInt8]] {
            var client = TLSClientConnection(configuration())
            _ = try client.written()
            #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try client.take(TestRecords.plain(.changeCipherSpec, bad)) }
        }
        // Not between a message's parts.
        var split = TLSClientConnection(configuration())
        _ = try split.written()
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try split.take(TestRecords.plain(.handshake, [2, 0, 0]) + good) }
        // Nor protected.
        var sender = Peer(server: TestServer())
        var connected = try connect(&sender)
        let record = sender.writing!.seal([1], .changeCipherSpec)
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try connected.take(record) }
    }

    /// A HelloRetryRequest over records: the change_cipher_spec goes before the second ClientHello, and only there.
    @Test func helloRetryRequest() throws {
        var options = TestServer.Options()
        (options.group, options.requestsCertificate) = (.secp384r1, true)
        var client = TLSClientConnection(configuration()), peer = Peer(server: TestServer(options))
        let first = try Peer.hello(client.written())
        _ = try client.take(TestRecords.plain(.handshake, peer.server.helloRetryRequest(for: first)))
        let second = try client.written()
        #expect(second.starts(with: [20, 3, 3, 0, 1, 1, 22, 3, 3]))
        _ = try client.take(peer.answer(second))
        var last = try client.written()
        try peer.finish(&last, changeCipherSpec: false)
        #expect(last.isEmpty && client.status == .connected)
    }

    // MARK: Malformed records

    @Test func malformedRecords() throws {
        for (bytes, error) in [
            (Array("HTTP/1.1 400 Bad Request\r\n\r\n".utf8), .failed(.notTLS)),
            ([23, 3, 3, 0, 20], .failed(.unexpectedMessage)), // Protected, before there are keys.
            ([22, 3, 3, 0x40, 0x01], .failed(.recordOverflow)),
            ([22, 3, 3, 0, 0], .failed(.unexpectedMessage)),
            ([21, 3, 3, 0, 2, 2, 40], .peerAlert(.handshakeFailure)),
            ([21, 3, 3, 0, 2, 2, 70], .unsupportedServerVersion),
            ([21, 3, 3, 0, 2, 1, 0], .peerAlert(.closeNotify)),
            ([21, 3, 3, 0, 1, 2], .failed(.decodeError)),
            ([21, 3, 3, 0, 2, 2, 99], .failed(.illegalParameter)),
        ] as [([UInt8], TLSClientError)] {
            var client = TLSClientConnection(configuration())
            _ = try client.written()
            #expect(throws: error) { _ = try client.take(bytes) }
            #expect(client.status == .failed)
            #expect(throws: error) { try client.receiveEnd() }
            // The alert, unprotected; none in answer to one.
            let alert = try client.written()
            #expect(alert == (error.alertToSend.map { [21, 3, 3, 0, 2, 2, $0.rawValue] } ?? []))
        }
    }

    /// Plain records after ServerHello, application data before Finished, and records too long.
    @Test func recordsOutOfPlace() throws {
        func afterServerHello(_ record: (inout TestRecords) -> [UInt8]) throws -> TLSClientError? {
            var client = TLSClientConnection(configuration()), server = TestServer()
            let hello = try server.serverHello(for: Peer.hello(client.written()))
            _ = try client.take(TestRecords.plain(.handshake, hello))
            var sealing = TestRecords(server.serverHandshake!)
            do throws(TLSClientError) {
                _ = try client.take(record(&sealing))
                return nil
            } catch {
                // The alert, under the handshake's keys.
                var written = try client.written()
                if let alert = error.alertToSend {
                    var opening = TestRecords(server.clientHandshake!)
                    #expect(try opening.open(&written).content == [2, alert.rawValue])
                }
                #expect(written.isEmpty)
                return error
            }
        }
        #expect(try afterServerHello { _ in TestRecords.plain(.handshake, [8, 0, 0, 2, 0, 0]) } == .failed(.unexpectedMessage))
        #expect(try afterServerHello { _ in TestRecords.plain(.alert, [2, 40]) } == .failed(.unexpectedMessage))
        #expect(try afterServerHello { $0.seal([1, 2, 3]) } == .failed(.unexpectedMessage))
        #expect(try afterServerHello { $0.seal([], .handshake) } == .failed(.unexpectedMessage))
        #expect(try afterServerHello { $0.seal([2, 40], .alert) } == .peerAlert(.handshakeFailure))
        #expect(try afterServerHello { $0.seal([2, 70], .alert) } == .peerAlert(.protocolVersion))
        #expect(try afterServerHello { $0.seal([8], .handshake) + $0.seal([2, 40], .alert) } == .failed(.unexpectedMessage))
        #expect(try afterServerHello { _ in [23, 3, 3, 0x41, 0x01] } == .failed(.recordOverflow))
        #expect(try afterServerHello { _ in [23, 3, 3, 0, 16] + [UInt8](repeating: 0, count: 16) } == .failed(.badRecordMAC))
        #expect(try afterServerHello { _ in [23, 3, 3, 0, 40] + [UInt8](repeating: 0, count: 40) } == .failed(.badRecordMAC))
    }

    // MARK: Closing and alerts

    @Test func closing() throws {
        // The peer first: what it sent before counts, what it sends after doesn't, and this side can still write.
        var peer = Peer(server: TestServer())
        var client = try connect(&peer)
        let end = peer.writing!.seal([1, 2]) + peer.writing!.seal([1, 0], .alert) + peer.writing!.seal([3])
        var waiting = end
        #expect(try client.received(&waiting) == [1, 2])
        #expect(client.status == .peerClosed)
        try client.receiveEnd()
        var bytes = try client.written([7])
        #expect(try peer.reading!.open(&bytes).content == [7])
        client.close()
        client.close()
        bytes = try client.written([8])
        let (type, content) = try peer.reading!.open(&bytes)
        #expect(type == .alert && content == [1, 0] && bytes.isEmpty)
        // This side first: the peer's data still comes.
        var other = Peer(server: TestServer())
        var closing = try connect(&other)
        closing.close()
        _ = try closing.written()
        #expect(try closing.take(other.writing!.seal([9])) == [9])
        #expect(throws: TLSClientError.truncated) { try closing.receiveEnd() }
    }

    /// Closed before the handshake is done, before and after there are keys: one close_notify, and that is the end.
    @Test func closingDuringTheHandshake() throws {
        for hasKeys in [false, true] {
            var client = TLSClientConnection(configuration()), server = TestServer()
            let hello = try server.serverHello(for: Peer.hello(client.written()))
            if hasKeys { _ = try client.take(TestRecords.plain(.handshake, hello)) }
            client.close()
            #expect(client.status == .failed)
            var written = try client.written([1])
            if hasKeys {
                var opening = TestRecords(server.clientHandshake!)
                #expect(try opening.open(&written).content == [1, 0])
                #expect(written.isEmpty)
            } else {
                #expect(written == [21, 3, 3, 0, 2, 1, 0])
            }
            #expect(throws: TLSClientError.failed(.userCanceled)) { _ = try client.take(TestRecords.plain(.handshake, hello)) }
            #expect(try client.written().isEmpty)
        }
    }

    /// user_canceled ends nothing, whatever its level, in the handshake or after it: close_notify does, which is to follow (RFC 8446, 6.1). Without that the end of
    /// the transport is still a truncation. A server may send a few of them.
    @Test(arguments: [1, 2] as [UInt8]) func userCanceled(level: UInt8) throws {
        let canceled = [level, TLSAlert.userCanceled.rawValue]
        /// What a connected client makes of some records: its data, or its error.
        func outcome(_ records: (inout TestRecords) -> [UInt8]) throws -> (data: [UInt8]?, error: TLSClientError?, end: TLSClientError?) {
            var peer = Peer(server: TestServer())
            var client = try connect(&peer)
            do throws(TLSClientError) {
                let data = try client.take(records(&peer.writing!))
                do throws(TLSClientError) { try client.receiveEnd() } catch { return (data, nil, error) }
                return (data, nil, nil)
            } catch { return (nil, error, nil) }
        }
        #expect(try outcome { $0.seal([1, 2]) + $0.seal(canceled, .alert) } == ([1, 2], nil, .truncated))
        #expect(try outcome { $0.seal(canceled, .alert) + $0.seal([3]) + $0.seal([1, 0], .alert) } == ([3], nil, nil))
        // Another alert after it is that alert; nine are too many.
        #expect(try outcome { $0.seal(canceled, .alert) + $0.seal([2, 80], .alert) } == (nil, .peerAlert(.internalError), nil))
        #expect(try outcome { records in Array((0..<8).map { _ in records.seal(canceled, .alert) }.joined()) } == ([], nil, .truncated))
        #expect(try outcome { records in Array((0..<9).map { _ in records.seal(canceled, .alert) }.joined()) } == (nil, .failed(.unexpectedMessage), nil))

        // In the handshake: unprotected before ServerHello, and under its keys.
        for hasKeys in [false, true] {
            for (count, error) in [(1, TLSClientError.peerAlert(.closeNotify)), (8, .peerAlert(.closeNotify)), (9, .failed(.unexpectedMessage))] {
                var client = TLSClientConnection(configuration()), server = TestServer()
                let hello = try server.serverHello(for: Peer.hello(client.written()))
                if hasKeys { _ = try client.take(TestRecords.plain(.handshake, hello)) }
                var sealing = TestRecords(server.serverHandshake!)
                func alert(_ content: [UInt8]) -> [UInt8] { hasKeys ? sealing.seal(content, .alert) : TestRecords.plain(.alert, content) }
                for _ in 0..<min(count, 8) { #expect(try client.take(alert(canceled)).isEmpty) }
                #expect(client.status == .handshaking)
                let last = alert(count == 9 ? canceled : [1, 0])
                #expect(throws: error) { _ = try client.take(last) }
            }
        }
    }

    @Test func alertsAfterTheHandshake() throws {
        var peer = Peer(server: TestServer())
        var client = try connect(&peer)
        let alert = peer.writing!.seal([2, TLSAlert.internalError.rawValue], .alert)
        #expect(throws: TLSClientError.peerAlert(.internalError)) { _ = try client.take(alert) }
        #expect(try client.written([1]).isEmpty)
        // A forged record: bad_record_mac, under the application's keys, and no more data out.
        var sender = Peer(server: TestServer())
        var other = try connect(&sender)
        var forged = sender.writing!.seal([1])
        forged[8] ^= 1
        #expect(throws: TLSClientError.failed(.badRecordMAC)) { _ = try other.take(forged) }
        var written = try other.written([1])
        let (type, content) = try sender.reading!.open(&written)
        #expect(type == .alert && content == [2, 20] && written.isEmpty)
    }

    /// The traffic secrets are gone once the connection has its keys, and after a failure, but not before its alert is sealed; unless they're wanted.
    @Test func secretsForgotten() throws {
        func secrets(_ client: borrowing TLSClientConnection) -> [TLSSecret?] {
            [client.secret(.handshake, .client), client.secret(.handshake, .server), client.secret(.application, .client), client.secret(.application, .server)]
        }
        for keeps in [false, true] {
            var configuration = configuration()
            configuration.keepsTrafficSecrets = keeps
            var client = TLSClientConnection(configuration), peer = Peer(server: TestServer())
            _ = try client.take(peer.answer(client.written()))
            #expect(client.status == .connected)
            #expect(secrets(client).allSatisfy { ($0 != nil) == keeps })
            var last = try client.written([7])
            try peer.finish(&last)
            #expect(try peer.reading!.open(&last).content == [7])
        }
        var client = TLSClientConnection(configuration()), peer = Peer(server: TestServer())
        var bytes = try peer.answer(client.written())
        _ = try client.received(&bytes)
        #expect(client.secret(.handshake, .client) != nil)
        client.rejectCertificate(.certificateExpired)
        #expect(secrets(client).allSatisfy { $0 == nil })
        var written = try client.written()
        var opening = TestRecords(peer.server.clientHandshake!)
        #expect(try opening.open(&written).content == [2, 45])
    }

    @Test func refusedCertificate() throws {
        var client = TLSClientConnection(configuration()), peer = Peer(server: TestServer())
        var bytes = try peer.answer(client.written())
        _ = try client.received(&bytes)
        #expect(client.status == .certificateDecision)
        client.rejectCertificate(.certificateExpired)
        #expect(client.status == .failed)
        var written = try client.written([1])
        var opening = TestRecords(peer.server.clientHandshake!)
        #expect(try opening.open(&written).content == [2, 45])
        #expect(written.isEmpty)
    }

    // MARK: Key updates

    /// The peer's updates followed, each request answered, several at once with one; tickets skipped.
    @Test func peerKeyUpdates() throws {
        var peer = Peer(server: TestServer())
        var client = try connect(&peer)
        for round in 0..<5 {
            var records = peer.writing!.seal([4, 0, 0, 1, 0], .handshake)
            for _ in 0...round {
                records += peer.writing!.seal([24, 0, 0, 1, 1], .handshake)
                peer.writing!.protection.update()
            }
            records += peer.writing!.seal([UInt8(round)])
            #expect(try client.take(records) == [UInt8(round)])
            #expect(client.hasPendingOutput == true)
            var written = try client.written([0xAA])
            let (type, content) = try peer.reading!.open(&written)
            #expect(type == .handshake && content == [24, 0, 0, 1, 0])
            peer.reading!.protection.update()
            #expect(try peer.reading!.open(&written).content == [0xAA])
            #expect(written.isEmpty)
        }
        // Not asked for: followed, not answered.
        let update = peer.writing!.seal([24, 0, 0, 1, 0], .handshake)
        peer.writing!.protection.update()
        #expect(try client.take(update + peer.writing!.seal([6])) == [6])
        #expect(client.hasPendingOutput == false)
        // Data in the record of the update, under the old key: RFC 8446, 5.1.
        let spanning = peer.writing!.seal([24, 0, 0, 1, 0, 4], .handshake)
        #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try client.take(spanning) }
    }

    /// Memory given back wherever the program likes, also with a KeyUpdate or half a record waiting: the same bytes, and all of them.
    @Test(arguments: [100, 7, 40_000]) func memoryReleased(room: Int) throws {
        var client = TLSClientConnection(TLSClientHandshake(configuration()), recordLimit: 5), peer = Peer(server: TestServer())
        client.releaseMemory()
        _ = try client.take(peer.answer(client.written(room: room)))
        client.releaseMemory()
        let isPending = client.hasPendingOutput
        #expect(isPending)
        var last = try client.written(room: room)
        try peer.finish(&last)
        for round in 0..<12 {
            let request = peer.writing!.seal([24, 0, 0, 1, 1], .handshake)
            peer.writing!.protection.update()
            #expect(try client.take(request).isEmpty)
            client.releaseMemory()
            // Its first bytes only, and then the rest.
            var written: [UInt8] = [], message = SampleBytes.random(300 * round, seed: UInt64(round)), consumed = 0
            for size in [10, 50] {
                try written.append(writingUpTo: size) { output throws(TLSClientError) in
                    consumed += try client.write(message.span.bytes.extracting(droppingFirst: consumed), into: &output).consumed
                }
                client.releaseMemory()
            }
            written += try client.written(Array(message[consumed...]), room: room)
            client.releaseMemory()
            var opened: [UInt8] = []
            while !written.isEmpty {
                let (type, content) = try peer.reading!.open(&written)
                if type == .handshake { peer.reading!.protection.update() } else { opened += content }
            }
            #expect(opened == message)
            message = []
        }
        client.close()
        client.releaseMemory()
        var closing = try client.written(room: room)
        #expect(try peer.reading!.open(&closing).type == .alert)
    }

    /// This side updates its own keys before their limit.
    @Test func ownKeyUpdates() throws {
        var peer = Peer(server: TestServer())
        var client = try connect(&peer, recordLimit: 4)
        var updates = 0
        for index in 0..<20 {
            var written = try client.written([UInt8(index)])
            var (type, content) = try peer.reading!.open(&written)
            if type == .handshake {
                #expect(content == [24, 0, 0, 1, 0])
                updates += 1
                peer.reading!.protection.update()
                (type, content) = try peer.reading!.open(&written)
            }
            #expect(type == .applicationData && content == [UInt8(index)] && written.isEmpty)
        }
        #expect(updates == 6)
    }
}
