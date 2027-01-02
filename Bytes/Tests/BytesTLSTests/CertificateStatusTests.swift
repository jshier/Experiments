import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

/// A stapled OCSP response's way through a handshake (RFC 6066, 8; RFC 8446, 4.4.2.1): asked for, where a server may put it, and where not.
struct CertificateStatusTests {
    private static let response: [UInt8] = [0x30, 0x03, 0x0A, 0x01, 0x03]
    /// `CertificateStatus`, with this in it.
    private static func status(_ response: [UInt8], type: UInt8 = 1) -> [UInt8] {
        var status = [type]
        status.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += response }
        return status
    }

    private static func configuration(_ version: TLSVersion, asks: Bool = true) -> TLSClientConfiguration {
        var configuration = TLSClientConfiguration(serverName: "a.test", minimumVersion: version, maximumVersion: version)
        configuration.requestsCertificateStatus = asks
        return configuration
    }

    @Test(arguments: TLSVersion.allCases) func asked(_ version: TLSVersion) throws {
        for asks in [false, true] {
            var client = TLSClientHandshake(Self.configuration(version, asks: asks))
            let offer = try TestServer.Offer(client.takeOutput(at: .initial))
            #expect(offer[5] == (asks ? [1, 0, 0, 0, 0] : nil))
        }
    }

    /// What a client made of a TLS 1.3 server whose certificates have these extension blocks.
    private func outcome13(_ blocks: [[(type: UInt16, contents: [UInt8])]], asks: Bool = true) throws -> (status: [UInt8]?, error: TLSClientError?) {
        var options = TestServer.Options()
        options.edit = { type, message in
            guard type == .certificate else { return }
            // The certificate, with its header: after the message's, no context, and the list's length.
            let count = 3 + Int(message[8]) << 16 + Int(message[9]) << 8 + Int(message[10])
            let certificate = Array(message[8..<(8 + count)])
            message = []
            message.appendMessage(.certificate) { body in
                body.append(0)
                body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                    for block in blocks {
                        list += certificate
                        list.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                            for item in block {
                                extensions.appendExtension(item.type) { $0 += item.contents }
                            }
                        }
                    }
                }
            }
        }
        var client = TLSClientHandshake(Self.configuration(.tls1_3, asks: asks)), server = TestServer(options)
        do {
            let hello = try server.serverHello(for: client.takeOutput(at: .initial))
            try client.receive(hello.span.bytes, at: .initial)
            let flight = Array(server.flight().joined())
            try client.receive(flight.span.bytes, at: .handshake)
        } catch let error as TLSClientError { return (nil, error) }
        #expect(client.status == .certificateDecision)
        return (client.certificateStatus, nil)
    }

    @Test func tls13() throws {
        let status = Self.status(Self.response)
        func check(_ blocks: [[(type: UInt16, contents: [UInt8])]], asks: Bool = true, _ expected: [UInt8]?, _ alert: TLSFailure? = nil) throws {
            let result = try outcome13(blocks, asks: asks)
            #expect(result.status == expected)
            #expect(result.error == alert.map { .failed($0) })
        }
        try check([[(5, status)]], Self.response)
        try check([[]], nil)
        try check([[(5, status)], [(5, Self.status([0x30, 0x00]))]], Self.response)
        try check([[], [(5, status)]], nil)
        try check([[(5, status)]], asks: false, nil, .unsupportedExtension)
        try check([[(18, [0, 0])]], nil, .unsupportedExtension)
        try check([[(10, status)]], nil, .illegalParameter)
        try check([[(5, status), (5, status)]], nil, .illegalParameter)
        try check([[(5, [])]], nil, .decodeError)
        try check([[(5, Self.status([]))]], nil, .decodeError)
        try check([[(5, status + [0])]], nil, .decodeError)
        try check([[(5, Array(status.dropLast()))]], nil, .decodeError)
        try check([[(5, Self.status(Self.response, type: 2))]], nil, .illegalParameter)
    }

    /// What a client made of a TLS 1.2 server that says it will send a status, or not, and then sends these messages after its certificate.
    private func outcome12(announced: [UInt8]?, _ statuses: [[UInt8]], asks: Bool = true, after: TLSHandshakeType = .certificate) throws -> (status: [UInt8]?, error: TLSClientError?) {
        var options = TLS12TestServer.Options()
        options.edit = { type, message in
            if type == .serverHello, let announced {
                // The extension block starts after the version, the random, the 4 bytes of session ID, the suite, and the compression.
                let start = 4 + 2 + 32 + 5 + 2 + 1
                var body = Array(message[4..<start]), block = Array(message[(start + 2)...])
                block.appendExtension(5) { $0 += announced }
                body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += block }
                message = []
                message.appendMessage(.serverHello) { $0 += body }
            } else if type == after {
                for status in statuses {
                    message.appendMessage(.certificateStatus) { $0 += status }
                }
            }
        }
        var client = TLSClientHandshake(Self.configuration(.tls1_2, asks: asks)), server = TLS12TestServer(options)
        do {
            let hello = try server.serverHello(for: client.takeOutput(at: .initial))
            try client.receive(hello.span.bytes, at: .initial)
            let flight = Array(server.flight().joined())
            try client.receive(flight.span.bytes, at: .initial)
            #expect(client.status == .certificateDecision)
            try client.acceptCertificate()
            // (Both sides hash it.)
            try server.takeKeyExchange(client.takeOutput(at: .initial))
            let isAccepted = server.accepts(client.takeOutput(at: .handshake))
            #expect(isAccepted)
            let finished = server.finished()
            try client.receive(finished.span.bytes, at: .handshake)
        } catch let error as TLSClientError { return (nil, error) }
        #expect(client.status == .complete)
        return (client.certificateStatus, nil)
    }

    @Test func tls12() throws {
        let status = Self.status(Self.response)
        func check(_ announced: [UInt8]?, _ statuses: [[UInt8]], asks: Bool = true, after: TLSHandshakeType = .certificate, _ expected: [UInt8]?, _ alert: TLSFailure? = nil) throws {
            let result = try outcome12(announced: announced, statuses, asks: asks, after: after)
            #expect(result.status == expected)
            #expect(result.error == alert.map { .failed($0) })
        }
        try check([], [status], Self.response)
        try check(nil, [], nil)
        // Announced, and not sent: allowed.
        try check([], [], nil)
        try check(nil, [status], nil, .unexpectedMessage)
        try check([], [status, status], nil, .unexpectedMessage)
        try check([], [status], after: .serverKeyExchange, nil, .unexpectedMessage)
        try check([], [status], asks: false, nil, .unsupportedExtension)
        try check([0], [status], nil, .decodeError)
        try check([], [[]], nil, .decodeError)
        try check([], [Self.status([])], nil, .decodeError)
        try check([], [status + [0]], nil, .decodeError)
        try check([], [Self.status(Self.response, type: 2)], nil, .illegalParameter)
    }
}
