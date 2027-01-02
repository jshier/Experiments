import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport

/// One of a server's messages, changed by a fuzzer's input before it's hashed and signed: what a server with the right keys can say, as nobody else gets that far.
///
/// The first byte has the message, and whether the server asks for another ClientHello first (QUIC's; of TLS 1.2, whether it knows the extended master secret); the second where the change begins, for the messages that it changes a part of;
/// the third how small the pieces of the second reading are. The rest is the message's, in place of all of it or that part.
struct FuzzedMessage: Sendable {
    enum Kind: UInt8, CaseIterable { case encryptedExtensions, certificate, certificateVerify, serverHello, someExtensions, certificateRequest }

    let kind: Kind, asksAgain: Bool, offset: Int, step: UInt8, contents: [UInt8]

    init?(_ input: RawSpan) {
        let bytes = [UInt8](copying: input)
        guard bytes.count > 3 else { return nil }
        kind = Kind(rawValue: bytes[0] & 0x3F % UInt8(Kind.allCases.count))!
        (asksAgain, offset, step, contents) = (bytes[0] & 0x40 != 0, Int(bytes[1]), bytes[2], Array(bytes[3...]))
    }

    /// Changes the message if it's the one.
    func edit(_ type: TLSHandshakeType, _ message: inout [UInt8]) {
        let (wanted, isPart): (TLSHandshakeType, Bool) = switch kind {
        case .encryptedExtensions: (.encryptedExtensions, false)
        case .someExtensions: (.encryptedExtensions, true)
        case .certificate: (.certificate, false)
        case .certificateVerify: (.certificateVerify, false)
        case .serverHello: (.serverHello, true)
        case .certificateRequest: (.certificateRequest, false)
        }
        if type == wanted { replace(&message, isPart: isPart) }
    }

    /// Puts the input's bytes into the message, and its length right.
    func replace(_ message: inout [UInt8], isPart: Bool) {
        let start = isPart ? min(4 + offset, message.count) : 4, end = isPart ? min(start + contents.count, message.count) : message.count
        message.replaceSubrange(start..<end, with: contents)
        let count = message.count - 4
        for index in 0..<3 { message[1 + index] = UInt8(truncatingIfNeeded: count >> (16 - 8 * index)) }
    }

    static var seeds: [[UInt8]] {
        [
            [1, 0, 7, 0, 0, 0, 7, 0, 0, 2, 0x30, 0, 0, 0], [2, 0, 90, 4, 3, 0, 8, 0x30, 6, 2, 1, 1, 2, 1, 1], [3, 0, 3, 3, 3], [3, 40, 30, 19, 1], [4, 10, 0, 1, 2, 3],
            [5, 0, 2, 0, 0, 8, 0, 13, 0, 4, 0, 2, 4, 3], [0x43, 0, 20, 3, 3],
        ]
    }
}

/// A TLS client and a server that a fuzzer writes, as ``FuzzedQUIC`` has them. The server's records are taken at once, and in small pieces by a second client that's the same
/// but for that: both must come to the same end.
public enum FuzzedTLS {
    private static func client() -> TLSClientConnection {
        // (The same random values each time, so that what was said to one client fits the next. It offers both versions: a client of TLS 1.2 alone makes its key late, from the
        // system's generator.)
        var generator = SplitMix64(seed: 7)
        let configuration = TLSClientConfiguration(
            serverName: "example.com", applicationProtocols: [Array("h2".utf8), Array("http/1.1".utf8)], offersPostQuantumKeyExchange: false
        )
        return TLSClientConnection(TLSClientHandshake(configuration, using: &generator))
    }

    /// What a client makes of a server's bytes.
    private struct Course {
        var data: [UInt8] = [], error: TLSClientError?, status = TLSClientConnection.Status.handshaking
        var version: TLSVersion?, applicationProtocol: [UInt8]?, certificateChain: [[UInt8]] = []
        /// What's written once all is read.
        var answer: [UInt8] = []

        init(_ client: inout TLSClientConnection, _ bytes: [UInt8], by step: Int) {
            var waiting: [UInt8] = [], given = 0
            do throws(TLSClientError) {
                while given < bytes.count {
                    let end = min(given + step, bytes.count)
                    waiting += bytes[given..<end]
                    given = end
                    try receive(&client, &waiting)
                    if client.status == .certificateDecision {
                        try client.acceptCertificate()
                        try receive(&client, &waiting)
                    }
                }
            } catch { self.error = error }
            (status, version, applicationProtocol, certificateChain) = (client.status, client.version, client.applicationProtocol, client.certificateChain)
            answer = FuzzedTLS.written(&client)
        }

        /// Takes what can be taken of `waiting`.
        private mutating func receive(_ client: inout TLSClientConnection, _ waiting: inout [UInt8]) throws(TLSClientError) {
            while true {
                var failure: TLSClientError?, progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
                data += [UInt8](unsafeUninitializedCapacity: 1 << 15) { buffer, count in
                    var output = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
                    do throws(TLSClientError) { progress = try client.receive(waiting.span.bytes, into: &output) } catch { failure = error }
                    count = output.finalize(for: UnsafeMutableRawBufferPointer(buffer))
                }
                if let failure { throw failure }
                waiting.removeFirst(progress.consumed)
                if progress.status != .needsOutput { return }
            }
        }
    }

    /// All that the client has to send.
    private static func written(_ client: inout TLSClientConnection) -> [UInt8] {
        var written: [UInt8] = []
        while true {
            var status = TransformStatus.needsInput
            written += [UInt8](unsafeUninitializedCapacity: 1 << 15) { buffer, count in
                var output = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
                if let progress = try? client.write(into: &output) { status = progress.status }
                count = output.finalize(for: UnsafeMutableRawBufferPointer(buffer))
            }
            if status != .needsOutput { return written }
        }
    }

    /// The same bytes for two clients, and what one of them doesn't say as the other does.
    private static func compare(_ bytes: [UInt8], _ step: Int) -> String? {
        var one = client(), other = client()
        _ = (written(&one), written(&other))
        let whole = Course(&one, bytes, by: max(bytes.count, 1)), pieces = Course(&other, bytes, by: step)
        if whole.error != pieces.error { return "at once: \(whole.error.map { "\($0)" } ?? "fine"), in pieces: \(pieces.error.map { "\($0)" } ?? "fine")" }
        if whole.status != pieces.status { return "at once it's \(whole.status), in pieces \(pieces.status)" }
        if whole.data != pieces.data { return "other data in pieces than at once" }
        // (A failure gets in before the answer to new keys that came with it.)
        if whole.error == nil, whole.answer != pieces.answer { return "at once an answer of \(whole.answer.count) bytes, in pieces another of \(pieces.answer.count)" }
        return (whole.version, whole.applicationProtocol, whole.certificateChain) == (pieces.version, pieces.applicationProtocol, pieces.certificateChain) ? nil : "another version, protocol, or certificate in pieces than at once"
    }

    /// The input as records after a handshake: each a type, a length, and as much of what follows, which `seal` seals.
    private static func records(_ input: [UInt8], _ seal: ([UInt8], TLSContentType) -> [UInt8]) -> [UInt8] {
        var result: [UInt8] = [], rest = input[...]
        while rest.count > 1 {
            let types: [TLSContentType] = [.handshake, .alert, .applicationData, .changeCipherSpec], type = types[Int(rest.first! & 3)]
            let contents = Array(rest.dropFirst(2).prefix(Int(rest.dropFirst().first!)))
            result += seal(contents, type)
            rest = rest.dropFirst(2 + contents.count)
        }
        return result
    }

    // MARK: TLS 1.3

    /// A server of TLS 1.3, one of whose messages is the input's (``FuzzedMessage``). With the first byte's highest bit the handshake is as it should be, and the records
    /// after it are the input's (tickets, new keys, alerts, data), or, with the next one too, all that the server ever says is, with nothing sealed.
    public static func server13(_ input: RawSpan) -> String? {
        guard let message = FuzzedMessage(input) else { return nil }
        let first = input.unsafeLoad(fromByteOffset: 0, as: UInt8.self), isMessage = first & 0x80 == 0
        if first & 0xC0 == 0xC0 { return compare(message.contents, 1 + Int(message.step)) }
        var options = TestServer.Options(), recorder = client()
        options.requestsCertificate = isMessage && message.kind == .certificateRequest
        if isMessage { options.edit = { message.edit($0, &$1) } }
        var server = TestServer(options)
        guard let hello = try? server.serverHello(for: Array(written(&recorder).dropFirst(5))) else { return "no ServerHello" }
        var bytes = TestRecords.plain(.handshake, hello) + TestRecords.plain(.changeCipherSpec, [1]), sealing = TestRecords(server.serverHandshake!)
        bytes += sealing.seal(Array(server.flight().joined()), .handshake)
        if !isMessage {
            guard Course(&recorder, bytes, by: bytes.count).status == .connected else { return "no connection" }
            var sealing = TestRecords(server.serverApplication!)
            bytes += records(message.contents) { contents, type in
                defer { if type == .handshake, contents.starts(with: [24, 0, 0, 1]), contents.count == 5 { sealing.protection.update() } }
                return sealing.seal(contents, type)
            }
        }
        return compare(bytes, 1 + Int(message.step))
    }

    public static var seeds13: [[UInt8]] {
        FuzzedMessage.seeds + [
            [0, 0, 50, 0, 7, 0, 16, 0, 3, 0, 1, 2], [0, 0, 8, 0, 9, 0, 16, 0, 5, 0, 3, 2, 104, 50],
            // A ticket; new keys, asked for and not; data and the end.
            [0x80, 0, 5, 0, 25, 4, 0, 0, 21, 0, 0, 0, 60, 1, 2, 3, 4, 1, 7, 0, 6, 1, 2, 3, 4, 5, 6, 0, 0], [0x80, 0, 5, 0, 5, 24, 0, 0, 1, 1, 2, 3, 65, 66, 67],
            [0x80, 0, 200, 2, 2, 65, 66, 1, 2, 1, 0], [0xC0, 0, 2, 22, 3, 3, 0, 4, 2, 0, 0, 0], [0xC0, 0, 9, 21, 3, 3, 0, 2, 2, 40],
        ]
    }

    // MARK: TLS 1.2

    /// A server of TLS 1.2, as ``server13(_:)`` has one. Its messages that the input can change: ServerHello, Certificate, ServerKeyExchange with its signature and without,
    /// CertificateRequest, and ServerHelloDone. What changes after the client's answer (its Finished, and data) is the records'.
    public static func server12(_ input: RawSpan) -> String? {
        guard let message = FuzzedMessage(input) else { return nil }
        let first = input.unsafeLoad(fromByteOffset: 0, as: UInt8.self), isMessage = first & 0x80 == 0
        if first & 0xC0 == 0xC0 { return compare(message.contents, 1 + Int(message.step)) }
        var options = TLS12TestServer.Options(), recorder = client()
        options.requestsCertificate = isMessage && message.kind == .certificateRequest
        options.hasExtendedMasterSecret = !message.asksAgain
        // (A ticket, if the client asks for one.)
        if message.offset & 1 != 0 { options.ticket = [7, 7, 7] }
        if isMessage {
            options.edit = { type, bytes in
                switch (message.kind, type) {
                case (.certificateVerify, .serverKeyExchange), (.encryptedExtensions, .serverHelloDone): message.replace(&bytes, isPart: false)
                case (.someExtensions, .serverKeyExchange): message.replace(&bytes, isPart: true)
                case (.serverHello, _), (.certificate, _), (.certificateRequest, _): message.edit(type, &bytes)
                default: break
                }
            }
        }
        var server = TLS12TestServer(options)
        guard let hello = try? server.serverHello(for: Array(written(&recorder).dropFirst(5))) else { return "no ServerHello" }
        var bytes = TestRecords.plain(.handshake, hello + Array(server.flight().joined()))
        guard !isMessage else { return compare(bytes, 1 + Int(message.step)) }
        guard let rest = afterwards(Course(&recorder, bytes, by: bytes.count).answer, &server, message.contents) else { return "no connection" }
        bytes += rest
        return compare(bytes, 1 + Int(message.step))
    }

    /// What the server says once it has the client's key and Finished: its own, and the input's records; `nil` if the client didn't get so far.
    private static func afterwards(_ answer: [UInt8], _ server: inout TLS12TestServer, _ input: [UInt8]) -> [UInt8]? {
        guard answer.count > 5 else { return nil }
        let count = 5 + Int(answer[3]) << 8 + Int(answer[4])
        guard (try? server.takeKeyExchange(Array(answer[5..<count]))) != nil, let keys = server.keys else { return nil }
        // (A ChangeCipherSpec of six bytes between.)
        var reading = TLS12TestRecords(keys.client), writing = TLS12TestRecords(keys.server), rest = Array(answer[(count + 6)...])
        guard let finished = try? reading.open(&rest), server.accepts(finished.content) else { return nil }
        let ticket = server.owesTicket ? TestRecords.plain(.handshake, server.newSessionTicket()) : []
        return ticket + TestRecords.plain(.changeCipherSpec, [1]) + writing.seal(server.finished(), .handshake) + records(input) { writing.seal($0, $1) }
    }

    public static var seeds12: [[UInt8]] {
        FuzzedMessage.seeds + [
            [3, 41, 9, 0, 9, 0, 16, 0, 5, 0, 3, 2, 104, 50], [4, 0, 9, 3, 0, 29, 32], [2, 0, 9, 3, 0, 29, 32] + [UInt8](repeating: 9, count: 32) + [4, 3, 0, 8, 0x30, 6, 2, 1, 1, 2, 1, 1],
            [5, 0, 2, 1, 64, 0, 2, 4, 3, 0, 0],
            [0x80, 1, 5, 2, 2, 65, 66, 1, 2, 1, 0], [0x80, 0, 5, 0, 4, 0, 0, 0, 0, 2, 3, 65, 66, 67], [0xC0, 0, 2, 22, 3, 3, 0, 4, 2, 0, 0, 0],
        ]
    }
}
