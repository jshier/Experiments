import Benchmark
import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport

// BytesTLS's client: a whole handshake (keys made, the server's flight checked, Finished sealed) against a server's
// recorded answer, which a client from the same seed takes every time; then application records through a connection, to
// compare with the record layer's own rows ("TLS open 4 MB", "TLS seal 4 MB"), and the gates: nothing allocated a record.

final class TLSClientFixture {
    /// The hybrid group only where a row names it: the others measure what they always have.
    let group: TLSNamedGroup
    static let configuration = TLSClientConfiguration(
        serverName: "example.com", applicationProtocols: [Array("http/1.1".utf8)], offersPostQuantumKeyExchange: false
    )
    static let hybridConfiguration = TLSClientConfiguration(serverName: "example.com", applicationProtocols: [Array("http/1.1".utf8)])
    static let recordByteCount = 1 << 14

    /// The server's records up to its Finished.
    let answer: [UInt8]
    let plaintext = (0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) }
    /// `plaintext` from the server.
    let records: [UInt8]
    var output = [UInt8](repeating: 0, count: (4 << 20) + (64 << 10))
    var connection: TLSClientConnection

    init(_ identity: ServerIdentity.Kind, group: TLSNamedGroup = .x25519) {
        self.group = group
        var options = TestServer.Options()
        (options.identity, options.group, options.applicationProtocol) = (identity, group, "http/1.1")
        var server = TestServer(options)
        var handshake = Self.handshake(group)
        let hello = try! server.serverHello(for: handshake.takeOutput(at: .initial))
        let flight = Array(server.flight().joined())
        var sealing = TestRecords(server.serverHandshake!)
        answer = TestRecords.plain(.handshake, hello) + TestRecords.plain(.changeCipherSpec, [1]) + sealing.seal(flight, .handshake)
        var writing = TestRecords(server.serverApplication!)
        var records: [UInt8] = []
        for start in stride(from: 0, to: plaintext.count, by: Self.recordByteCount) {
            records += writing.seal(Array(plaintext[start..<(start + Self.recordByteCount)]))
        }
        self.records = records
        connection = TLSClientConnection(Self.handshake(group))
        precondition(Self.connect(&connection, answer, &output) > 0)
    }

    static func handshake(_ group: TLSNamedGroup = .x25519) -> TLSClientHandshake {
        let configuration = group == .x25519MLKEM768 ? hybridConfiguration : configuration
        var generator = SplitMix64(seed: 0x7154)
        return TLSClientHandshake(configuration, using: &generator)
    }

    /// The client's whole handshake; the bytes it writes.
    @inline(never)
    static func connect(_ connection: inout TLSClientConnection, _ answer: [UInt8], _ output: inout [UInt8]) -> Int {
        output.withOutputRawSpan { span in
            try! connection.write(into: &span)
            let progress = try! connection.receive(answer.span.bytes, into: &span)
            precondition(progress.consumed == answer.count && connection.status == .certificateDecision)
            try! connection.acceptCertificate()
            try! connection.write(into: &span)
            precondition(connection.status == .connected)
            return span.byteCount
        }
    }

    func handshakeByteCount() -> Int {
        var connection = TLSClientConnection(Self.handshake(group))
        return Self.connect(&connection, answer, &output)
    }

    /// Opens all of `records` a receive buffer (64 KB) at a time; the bytes opened.
    @inline(never)
    func receiveAll() -> Int {
        connection.replay(from: 0)
        let records = records
        return output.withOutputRawSpan { span in
            var offset = 0
            while offset < records.count {
                let end = min(offset + (64 << 10), records.count)
                offset += try! connection.receive(records.span.bytes.extracting(offset..<end), into: &span).consumed
            }
            return span.byteCount
        }
    }

    /// Seals all of `plaintext`; the bytes written.
    @inline(never)
    func sendAll() -> Int {
        let plaintext = plaintext
        return output.withOutputRawSpan { span in
            let progress = try! connection.write(plaintext.span.bytes, into: &span)
            precondition(progress.consumed == plaintext.count)
            return span.byteCount
        }
    }
}

/// The same over TLS 1.2: the server's first flight and its last recorded, a client from the same seed answering as it did.
final class TLS12ClientFixture {
    let first: [UInt8], last: [UInt8]
    let plaintext = (0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) }
    let records: [UInt8]
    var output = [UInt8](repeating: 0, count: (4 << 20) + (64 << 10))
    var connection: TLSClientConnection

    init() {
        var options = TLS12TestServer.Options()
        options.applicationProtocol = "http/1.1"
        var server = TLS12TestServer(options)
        var handshake = TLSClientFixture.handshake()
        let flight = try! server.serverHello(for: handshake.takeOutput(at: .initial)) + Array(server.flight().joined())
        try! handshake.receive(flight.span.bytes, at: .initial)
        try! handshake.acceptCertificate()
        try! server.takeKeyExchange(handshake.takeOutput(at: .initial))
        precondition(server.accepts(handshake.takeOutput(at: .handshake)))
        var writing = TLS12TestRecords(server.keys!.server)
        first = TestRecords.plain(.handshake, flight)
        last = TestRecords.plain(.changeCipherSpec, [1]) + writing.seal(server.finished(), .handshake)
        var records: [UInt8] = []
        for start in stride(from: 0, to: plaintext.count, by: TLSClientFixture.recordByteCount) {
            records += writing.seal(Array(plaintext[start..<(start + TLSClientFixture.recordByteCount)]))
        }
        self.records = records
        connection = TLSClientConnection(TLSClientFixture.handshake())
        precondition(Self.connect(&connection, first, last, &output) > 0)
    }

    @inline(never)
    static func connect(_ connection: inout TLSClientConnection, _ first: [UInt8], _ last: [UInt8], _ output: inout [UInt8]) -> Int {
        output.withOutputRawSpan { span in
            try! connection.write(into: &span)
            _ = try! connection.receive(first.span.bytes, into: &span)
            try! connection.acceptCertificate()
            try! connection.write(into: &span)
            let progress = try! connection.receive(last.span.bytes, into: &span)
            precondition(progress.consumed == last.count && connection.status == .connected)
            return span.byteCount
        }
    }

    func handshakeByteCount() -> Int {
        var connection = TLSClientConnection(TLSClientFixture.handshake())
        return Self.connect(&connection, first, last, &output)
    }

    /// As `TLSClientFixture`'s. (The server's Finished was record 0.)
    @inline(never)
    func receiveAll() -> Int {
        connection.replay(from: 1)
        let records = records
        return output.withOutputRawSpan { span in
            var offset = 0
            while offset < records.count {
                let end = min(offset + (64 << 10), records.count)
                offset += try! connection.receive(records.span.bytes.extracting(offset..<end), into: &span).consumed
            }
            return span.byteCount
        }
    }

    @inline(never)
    func sendAll() -> Int {
        let plaintext = plaintext
        return output.withOutputRawSpan { span in
            let progress = try! connection.write(plaintext.span.bytes, into: &span)
            precondition(progress.consumed == plaintext.count)
            return span.byteCount
        }
    }
}

func registerTLSClientBenchmarks() {
    let p256 = Lazy { TLSClientFixture(.p256) }
    let rsa = Lazy { TLSClientFixture(.rsaSHA256) }
    let hybrid = Lazy { TLSClientFixture(.p256, group: .x25519MLKEM768) }
    register("TLS client handshake (X25519, P-256): Bytes", p256) { $0.handshakeByteCount() }
    register("TLS client handshake (X25519MLKEM768, P-256): Bytes", hybrid) { $0.handshakeByteCount() }
    register("TLS client handshake (X25519, RSA-2048): Bytes", rsa) { $0.handshakeByteCount() }
    register("TLS client receive 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, p256, check: { f, count in
        count == f.plaintext.count && f.output.prefix(count).elementsEqual(f.plaintext)
    }) { $0.receiveAll() }
    register("TLS client send 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, p256, check: { f, count in
        count == f.plaintext.count / TLSClientFixture.recordByteCount * TLSRecord.size(content: TLSClientFixture.recordByteCount)
    }) { $0.sendAll() }
    // The gates: a record allocates nothing either way; a handshake as much as it does today.
    register("Allocations:TLS_client_records", configuration: Fixtures.allocationConfiguration, p256) { $0.receiveAll() + $0.sendAll() }
    register("Allocations:TLS_client_handshake", configuration: Fixtures.countConfiguration(mallocs: 2, syscalls: 0), p256) { $0.handshakeByteCount() }
    // One more: ML-KEM's private key, expanded.
    register("Allocations:TLS_client_handshake_hybrid", configuration: Fixtures.countConfiguration(mallocs: 3, syscalls: 0), hybrid) { $0.handshakeByteCount() }
    let tls12 = Lazy { TLS12ClientFixture() }
    register("TLS 1.2 client handshake (X25519, P-256): Bytes", tls12) { $0.handshakeByteCount() }
    register("TLS 1.2 client receive 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, tls12, check: { f, count in
        count == f.plaintext.count && f.output.prefix(count).elementsEqual(f.plaintext)
    }) { $0.receiveAll() }
    register("TLS 1.2 client send 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, tls12, check: { f, count in
        count == f.plaintext.count + f.plaintext.count / TLSClientFixture.recordByteCount * 29
    }) { $0.sendAll() }
    register("Allocations:TLS12_client_records", configuration: Fixtures.allocationConfiguration, tls12) { $0.receiveAll() + $0.sendAll() }
    register("Allocations:TLS12_client_handshake", configuration: Fixtures.countConfiguration(mallocs: 2, syscalls: 0), tls12) { $0.handshakeByteCount() }
}
