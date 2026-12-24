import Bytes
import BytesCrypto
import BytesTLS

/// A session a ``TestServer`` can go on with: a ticket, and its key.
package struct TestSession: Equatable, Sendable {
    package var ticket: [UInt8]
    package var key: [UInt8]
}

package extension TestServer {
    /// A NewSessionTicket's fields; what's not valid is for a test to say.
    struct Ticket {
        package var lifetime: UInt32 = 7200
        package var ageAdd: UInt32 = 0xDEAD_BEEF
        package var nonce: [UInt8] = [0, 1]
        package var ticket = [UInt8]("a ticket".utf8)
        /// early_data's limit.
        package var earlyData: UInt32?
        /// Extensions, encoded, after that one.
        package var others: [UInt8] = []

        package init() {}

        package var message: [UInt8] {
            var message: [UInt8] = []
            func append(_ value: UInt32, to bytes: inout [UInt8]) {
                bytes.append(bigEndian: UInt16(value >> 16))
                bytes.append(bigEndian: UInt16(truncatingIfNeeded: value))
            }
            message.appendMessage(.newSessionTicket) { body in
                append(lifetime, to: &body)
                append(ageAdd, to: &body)
                body.append(sectionPrefixedBy: UInt8.self) { $0 += nonce }
                body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += ticket }
                body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                    if let earlyData { extensions.appendExtension(TLSExtensionType.earlyData) { append(earlyData, to: &$0) } }
                    extensions += others
                }
            }
            return message
        }
    }

    /// The client's last flight, which the keys of tickets depend on: after ``accepts(_:)``.
    mutating func finish(with flight: [UInt8]) {
        transcript.add(flight.span.bytes)
        let hash = transcript.hash
        resumptionSecret = schedule.secret("res master", transcriptHash: hash.bytes)
    }

    /// The session a ticket stands for.
    func session(_ ticket: Ticket) -> TestSession {
        var key = [UInt8](repeating: 0, count: options.suite.hashByteCount)
        var span = key.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        resumptionSecret!.expandLabel("resumption", context: ticket.nonce.span.bytes, into: &raw)
        return TestSession(ticket: ticket.ticket, key: key)
    }

    /// The tickets a ClientHello offers, each with its age, and their binders.
    static func offeredTickets(_ offer: Offer) throws -> (identities: [(ticket: [UInt8], age: UInt32)], binders: [[UInt8]], bindersByteCount: Int)? {
        guard let contents = offer[TLSExtensionType.preSharedKey] else { return nil }
        // RFC 8446, 4.2.11: the last extension, and never without the modes it may be used in.
        guard offer.extensions.last?.type == TLSExtensionType.preSharedKey, offer[TLSExtensionType.pskKeyExchangeModes] == [1, 1] else { throw TLSAlert.illegalParameter }
        var reader = TLSMessageReader(contents.span.bytes)
        var list = try TLSMessageReader(reader.vector(Byte2.self))
        var identities: [(ticket: [UInt8], age: UInt32)] = [], binders: [[UInt8]] = []
        while !list.isAtEnd {
            let ticket = try [UInt8](copying: list.vector(Byte2.self))
            try identities.append((ticket, UInt32(list.uint16()) << 16 | UInt32(list.uint16())))
        }
        let encoded = try reader.vector(Byte2.self)
        try reader.expectEnd()
        var binderList = TLSMessageReader(encoded)
        while !binderList.isAtEnd {
            try binders.append([UInt8](copying: binderList.vector(Byte.self)))
        }
        guard identities.count == binders.count, !binders.isEmpty else { throw TLSAlert.illegalParameter }
        return (identities, binders, encoded.byteCount + 2)
    }

    /// The first session offered that this server has, its binder checked: before the ClientHello is in the transcript.
    internal func session(offered offer: Offer, _ clientHello: [UInt8]) throws -> TestSession? {
        guard let offered = try Self.offeredTickets(offer), let session = options.sessions.first(where: { $0.ticket == offered.identities[0].ticket }),
              session.key.count == options.suite.hashByteCount else { return nil }
        var transcript = transcript
        transcript.add(Array(clientHello.dropLast(offered.bindersByteCount)).span.bytes)
        let hash = transcript.hash, nothing = TLSTranscript(suite: options.suite).hash
        let key = TLSKeySchedule(suite: options.suite, preSharedKey: session.key.span.bytes).secret("res binder", transcriptHash: nothing.bytes).finishedKey
        guard key.verifyData(transcriptHash: hash.bytes).array == offered.binders[0] else { throw TLSAlert.decryptError }
        return session
    }
}
