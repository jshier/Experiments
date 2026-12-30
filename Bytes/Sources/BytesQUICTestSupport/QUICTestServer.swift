import Bytes
package import BytesCrypto
package import BytesQUIC
import BytesTestSupport
package import BytesTLSTestSupport

// A small QUIC server in memory, for the client's tests: the same packet protection, headers, and ranges, but its own
// frames, streams, acknowledgements, and loss recovery, written the simplest way that works (arrays, fixed timeouts, no
// congestion window), so that the two sides don't share their mistakes. A test can put any frames it likes in a packet.

/// What a server's packet carries: kept until it's acknowledged, to be sent again when it's lost.
package enum ServerFrame: Equatable, Sendable {
    case crypto(level: Int, Range<Int>)
    case stream(UInt64, Range<Int>, isFinal: Bool)
    /// Frames as they go in the packet.
    case raw([UInt8])
}

package final class QUICTestServer {
    package struct Options: Sendable {
        package var tls = TestServer.Options()
        /// The server's connection ID.
        package var connectionID: [UInt8] = [0xF0, 0x67, 0xA5, 0x50, 0x2A, 0x42, 0x62, 0xB5]
        /// Asks for a Retry with this token.
        package var retryToken: [UInt8]?
        package var retryConnectionID: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE]
        /// Changes the transport parameters before they're encoded.
        package var editParameters: (@Sendable (inout QUICTransportParameters) -> Void)?
        /// Changes them encoded.
        package var editEncodedParameters: (@Sendable (inout [UInt8]) -> Void)?
        package var datagramByteCount = 1200
        /// The most CRYPTO bytes in a frame.
        package var cryptoFrameByteCount = 1000
        /// Only so many bytes of its ServerHello are ever sent: a handshake that never ends, though everything is acknowledged.
        package var helloByteCount = Int.max
        /// How long until what wasn't acknowledged is sent again, in nanoseconds.
        package var retransmissionTimeout: UInt64 = 200_000_000
        package var maximumInFlight = 128
        package var streamWindow = 1 << 20
        package var connectionWindow = 3 << 20
        package var confirmsHandshake = true
        /// Whether the first ClientHello gets a HelloRetryRequest (for `tls.group`, with `tls.cookie`).
        package var asksAgain = false
        /// Whether early data is taken with a session in `tls.sessions`.
        package var acceptsEarlyData = false
        /// Whether 0-RTT packets that come before their ClientHello are kept until it's there; or lost.
        package var keepsEarlyPackets = true
        /// How many packets come before they're acknowledged, or how much later the first of them is.
        package var acknowledgedPacketCount = 1
        package var acknowledgementDelay: UInt64 = 0
        /// The streams that never get more room than they began with.
        package var frozenStreams: Set<UInt64> = []

        package init() {
            tls.applicationProtocol = "h3"
        }
    }

    struct Sent {
        var time: UInt64
        var frames: [ServerFrame]
    }

    /// A level's packet number space.
    struct Space {
        var receiveKeys: QUICPacketKeys?
        var receiveHeader: QUICHeaderProtection?
        var sendKeys: QUICPacketKeys?
        var sendHeader: QUICHeaderProtection?
        var received = NumberRanges()
        var owesAcknowledgement = false
        /// The packets that came since the last acknowledgement, and when the first did.
        var owedPacketCount = 0, owedSince = UInt64.max
        var nextNumber: UInt64 = 0
        var sent: [UInt64: Sent] = [:]
        var queue: [ServerFrame] = []
        var cryptoIn: [UInt8] = []
        var cryptoReceived = NumberRanges()
        var cryptoOut: [UInt8] = []

        mutating func setKeys(receive: TLSSecret, send: TLSSecret) {
            (receiveKeys, receiveHeader) = (QUICPacketKeys(secret: receive), QUICHeaderProtection(secret: receive))
            (sendKeys, sendHeader) = (QUICPacketKeys(secret: send), QUICHeaderProtection(secret: send))
        }
    }

    /// A stream, both directions.
    package struct Stream {
        package var received: [UInt8] = []
        var ranges = NumberRanges()
        /// How many of its bytes the connection's limit counts.
        var countedByteCount = 0
        package var finalSize: Int?
        package var resetCode: UInt64?
        /// Of a RESET_STREAM_AT: the least said so far. (0 for RESET_STREAM.)
        package var reliableSize: Int?
        package var stopCode: UInt64?
        /// This side's reset: its code and final size.
        var sentReset: (code: UInt64, size: Int)?
        var outgoing: [UInt8] = []
        /// How much was sent once.
        package fileprivate(set) var queued = 0
        var isFinished = false
        var isEndQueued = false
        var sendLimit: UInt64 = 0
        var receiveLimit: UInt64 = 0

        /// Whether all of it arrived.
        package var isComplete: Bool {
            guard let finalSize else { return false }
            return finalSize == 0 || ranges.first == 0..<UInt64(finalSize)
        }

        /// How many bytes there are from the start without a gap.
        package var arrivedByteCount: Int { ranges.first.map { $0.lowerBound == 0 ? Int($0.upperBound) : 0 } ?? 0 }

        /// Whether it was reset, and what has to arrive nonetheless did.
        package var isResetComplete: Bool {
            guard let reliableSize else { return false }
            return reliableSize == 0 || ranges.first.map { $0.lowerBound == 0 && $0.upperBound >= reliableSize } ?? false
        }
    }

    package let options: Options
    package var tls: TestServer
    var spaces = [Space(), Space(), Space()]
    /// The token of every Initial packet that came.
    package private(set) var initialTokens: [[UInt8]] = []
    /// The client's destination connection ID in its first packet.
    package private(set) var originalDestination: [UInt8]?
    /// The client's own ID, which goes in every packet to it.
    package private(set) var clientID: [UInt8] = []
    package private(set) var clientParameters: QUICTransportParameters?
    /// The client's transport parameters as they came, and the server's own.
    package private(set) var encodedClientParameters: [UInt8] = []
    private var ownParameters = QUICTransportParameters()
    /// What DATAGRAM frames brought, in order.
    package var receivedDatagrams: [[UInt8]] = []
    /// The streams the client allows by now: bidirectional, unidirectional.
    package private(set) var streamLimits: [UInt64] = [0, 0]
    package private(set) var isHandshakeComplete = false
    package private(set) var streams: [UInt64: Stream] = [:]
    var connectionSendLimit: UInt64 = 0
    var connectionSent: UInt64 = 0
    var connectionReceived: UInt64 = 0
    var connectionReceiveLimit: UInt64 = 0
    /// Datagrams that go out as they are.
    package var datagrams: [[UInt8]] = []
    /// CONNECTION_CLOSE from the client: its type, code, and reason.
    package private(set) var closed: (type: UInt64, code: UInt64, reason: [UInt8])?
    /// What the client did that it mustn't.
    package private(set) var violations: [String] = []
    /// Every frame type received, by level.
    package private(set) var frameTypes: [Set<UInt64>] = [[], [], []]

    // Early data.
    private var earlyKeys: QUICPacketKeys?
    private var earlyHeader: QUICHeaderProtection?
    private var waitingEarlyPackets: [([UInt8], Int)] = []
    private var isReadingEarly = false
    /// The 0-RTT packets that came, whether or not they were read, and those that were.
    package private(set) var earlyPacketCount = 0, readEarlyPacketCount = 0
    private var firstFullNumber = UInt64.max
    /// The destination connection IDs they had.
    package private(set) var earlyDestinations: Set<[UInt8]> = []
    package private(set) var retiredConnectionIDs: [UInt64] = []
    package private(set) var pathResponses: [[UInt8]] = []
    package private(set) var receivedPacketCount = 0
    /// The first ClientHello's size, once it was answered with a HelloRetryRequest.
    private var firstHelloByteCount = 0
    package private(set) var lostPacketCount = 0

    // Key updates.
    var sendPhaseStart: UInt64 = 0
    /// Of 1-RTT packets.
    var largestAcknowledged: UInt64?
    package private(set) var sendPhase = false
    package private(set) var receivePhase = false
    var nextReceiveKeys: QUICPacketKeys?
    var receiveSecret: TLSSecret?
    var sendSecret: TLSSecret?

    package init(_ options: Options = Options()) {
        self.options = options
        tls = TestServer(options.tls)
    }

    var connectionID: [UInt8] { options.connectionID }

    // MARK: - Application

    /// Queues bytes on a stream.
    package func send(_ bytes: [UInt8], on id: UInt64, isFinal: Bool) {
        var stream = streams[id] ?? newStream(id)
        stream.outgoing += bytes
        stream.isFinished = isFinal
        streams[id] = stream
    }

    /// Puts frames in a packet of their own.
    package func inject(_ frames: [UInt8], level: Int = 2) {
        spaces[level].queue.append(.raw(frames))
    }

    /// Sends a datagram, once, in a packet of its own.
    package func sendDatagram(_ payload: [UInt8], hasLength: Bool = true) {
        datagrams.append(packet(Self.datagram(payload, hasLength: hasLength), level: 2))
    }

    package static func datagram(_ payload: [UInt8], hasLength: Bool = true) -> [UInt8] {
        var frame: [UInt8] = [hasLength ? 0x31 : 0x30]
        if hasLength { frame.append(UInt64(payload.count), as: .quic) }
        return frame + payload
    }

    /// Resets a stream, but for its first bytes if `reliableSize` isn't nil: that many, sent already or not.
    package func reset(_ id: UInt64, code: UInt64, reliableSize: Int?) {
        var stream = streams[id] ?? newStream(id)
        let size = min(stream.outgoing.count, max(stream.queued, reliableSize ?? 0))
        stream.outgoing.removeSubrange(size...)
        stream.isFinished = false
        stream.sentReset = (code, size)
        streams[id] = stream
        inject(Self.reset(id, code: code, finalSize: UInt64(size), reliableSize: reliableSize.map { UInt64(min($0, size)) }))
    }

    package static func reset(_ id: UInt64, code: UInt64, finalSize: UInt64, reliableSize: UInt64?) -> [UInt8] {
        var frame: [UInt8] = [reliableSize == nil ? 0x04 : 0x24]
        for value in [id, code, finalSize] + (reliableSize.map { [$0] } ?? []) {
            frame.append(value, as: .quic)
        }
        return frame
    }

    /// RESET_STREAM and RESET_STREAM_AT.
    private func receiveReset(_ id: UInt64, code: UInt64, finalSize: Int, reliableSize: Int) {
        var stream = streams[id] ?? newStream(id)
        if let known = stream.resetCode, known != code { violations.append("Stream \(id) reset with \(known), then \(code)") }
        if let known = stream.finalSize, known != finalSize { violations.append("Stream \(id) ends at \(known), then at \(finalSize)") }
        if reliableSize > finalSize || stream.received.count > finalSize { violations.append("Stream \(id) reset at \(finalSize) with more to come") }
        if finalSize > Int(stream.receiveLimit) { violations.append("Stream \(id) reset past its limit") }
        (stream.resetCode, stream.finalSize) = (code, finalSize)
        connectionReceived += UInt64(max(0, finalSize - stream.countedByteCount))
        stream.countedByteCount = max(stream.countedByteCount, finalSize)
        if connectionReceived > connectionReceiveLimit { violations.append("A reset past the connection's limit") }
        raiseLimit()
        stream.reliableSize = min(stream.reliableSize ?? .max, reliableSize)
        streams[id] = stream
    }

    /// Whether everything it sent was acknowledged.
    package var hasDelivered: Bool {
        spaces[2].sent.isEmpty && spaces[2].queue.isEmpty
            && streams.values.allSatisfy { $0.queued == $0.outgoing.count && ($0.isEndQueued || !$0.isFinished) }
    }

    package func updateKeys() {
        sendSecret = sendSecret!.quicUpdated
        spaces[2].sendKeys = QUICPacketKeys(secret: sendSecret!)
        sendPhase.toggle()
        sendPhaseStart = spaces[2].nextNumber
    }

    /// Whether the last key update is over: only then may another begin.
    package var canUpdateKeys: Bool { isHandshakeComplete && sendPhase == receivePhase && (largestAcknowledged ?? 0) >= sendPhaseStart }

    package var nextNumber: UInt64 {
        get { spaces[2].nextNumber }
        set { spaces[2].nextNumber = newValue }
    }

    private func newStream(_ id: UInt64) -> Stream {
        var stream = Stream()
        let parameters = clientParameters ?? QUICTransportParameters()
        stream.sendLimit = switch id & 3 {
        case 0: parameters.initialMaximumStreamDataBidirectionalLocal
        case 1: parameters.initialMaximumStreamDataBidirectionalRemote
        default: parameters.initialMaximumStreamDataUnidirectional
        }
        stream.receiveLimit = UInt64(options.streamWindow)
        return stream
    }

    // MARK: - Datagrams in

    package func receive(_ datagram: [UInt8], now: UInt64) {
        var rest = datagram, hasInitial = false
        while !rest.isEmpty {
            if rest[0] & 0x80 == 0 {
                receivePacket(&rest, numberOffset: 1 + connectionID.count, level: 2, now: now)
                break
            }
            guard let (destination, source, token, end, numberOffset, type) = Self.header(rest) else { break }
            var packet = Array(rest[..<end])
            rest.removeFirst(end)
            switch type {
            case .initial:
                // Any byte may be damaged: what the first packet says is believed once one authenticates.
                let count = receivedPacketCount, isFirst = spaces[0].received.isEmpty
                initialTokens.append(token)
                if let expected = options.retryToken {
                    // The token ends with the ID the client made up.
                    guard token.starts(with: expected) else {
                        if isFirst { sendRetry(expected + destination, to: destination, client: source) } // One from before, or none.
                        continue
                    }
                    if isFirst {
                        originalDestination = Array(token[expected.count...])
                        setInitialKeys(options.retryConnectionID)
                    }
                } else if isFirst {
                    originalDestination = destination
                    setInitialKeys(destination)
                }
                receivePacket(&packet, numberOffset: numberOffset, level: 0, now: now)
                if receivedPacketCount > count {
                    hasInitial = true
                    if !isFirst, clientID != source { violations.append("Another ID of the client's") }
                    clientID = source
                    if originalDestination!.count < 8 { violations.append("A first connection ID under 8 bytes") }
                }
            case .handshake:
                let count = receivedPacketCount
                receivePacket(&packet, numberOffset: numberOffset, level: 1, now: now)
                if receivedPacketCount > count, destination != connectionID { violations.append("A Handshake packet to another connection ID") }
            case .zeroRTT:
                earlyPacketCount += 1
                earlyDestinations.insert(destination)
                if earlyKeys != nil {
                    receiveEarlyPacket(&packet, numberOffset: numberOffset, now: now)
                } else if spaces[1].sendKeys == nil, options.keepsEarlyPackets { waitingEarlyPackets.append((packet, numberOffset)) }
            default: break // Not authenticated: damage makes any type of any packet.
            }
        }
        if hasInitial, datagram.count < 1200 { violations.append("An Initial packet in \(datagram.count) bytes") }
        guard spaces[1].sendKeys != nil, !waitingEarlyPackets.isEmpty else { return }
        for (packet, numberOffset) in waitingEarlyPackets where earlyKeys != nil {
            var packet = packet
            receiveEarlyPacket(&packet, numberOffset: numberOffset, now: now)
        }
        waitingEarlyPackets = []
    }

    private func receiveEarlyPacket(_ packet: inout [UInt8], numberOffset: Int, now: UInt64) {
        let expected = spaces[2].received.last?.upperBound ?? 0
        guard let header = Self.unmask(&packet, numberOffset: numberOffset, expected: expected, protection: &earlyHeader!),
              let payload = Self.open(packet, header: header.payload, number: header.number, keys: &earlyKeys!) else { return }
        receivedPacketCount += 1
        if header.number > firstFullNumber { violations.append("A 0-RTT packet after a 1-RTT one") }
        guard !spaces[2].received.contains(header.number) else { return }
        readEarlyPacketCount += 1
        spaces[2].received.insert(header.number..<(header.number + 1))
        isReadingEarly = true
        defer { isReadingEarly = false }
        do {
            if try receiveFrames(payload, level: 2, now: now) { spaces[2].owesAcknowledgement = true }
        } catch { violations.append("0-RTT frames that don't parse: \(hex(payload.prefix(64)))") }
    }

    package static func header(_ packet: [UInt8]) -> (destination: [UInt8], source: [UInt8], token: [UInt8], end: Int, numberOffset: Int, type: QUICPacket.LongType)? {
        guard let header = try? QUICPacket.LongHeader(packet.span.bytes), header.version == 1 else { return nil }
        return ([UInt8](copying: header.destination), [UInt8](copying: header.source), [UInt8](copying: header.token), header.end, header.numberOffset, header.type)
    }

    private func setInitialKeys(_ connectionID: [UInt8]) {
        let (client, server) = QUICInitialProtection.secrets(connectionID: connectionID.span.bytes)
        spaces[0].setKeys(receive: client, send: server)
    }

    private func sendRetry(_ token: [UInt8], to destination: [UInt8], client: [UInt8]) {
        datagrams.append(Self.retry(originalDestination: destination, source: options.retryConnectionID, token: token, client: client))
    }

    package static func retry(originalDestination: [UInt8], source: [UInt8], token: [UInt8], client: [UInt8] = []) -> [UInt8] {
        let packet: [UInt8] = [0xF0, 0, 0, 0, 1, UInt8(client.count)] + client + [UInt8(source.count)] + source + token
        let pseudo = [UInt8(originalDestination.count)] + originalDestination + packet
        return packet + QUICInitialProtection.retryTag(pseudoPacket: pseudo.span.bytes).bytes
    }

    private func receivePacket(_ packet: inout [UInt8], numberOffset: Int, level: Int, now: UInt64) {
        // (A server has no use for what comes before the client's Finished, and must not acknowledge it: RFC 9001 §5.7.)
        guard level < 2 || isHandshakeComplete, spaces[level].receiveKeys != nil, packet.count >= numberOffset + 20 else { return }
        let expected = spaces[level].received.last?.upperBound ?? 0
        guard let header = Self.unmask(&packet, numberOffset: numberOffset, expected: expected, protection: &spaces[level].receiveHeader!) else { return }
        var keys = spaces[level].receiveKeys!, isUpdate = false
        if level == 2, (packet[0] & 4 != 0) != receivePhase {
            keys = nextReceiveKeys!
            isUpdate = true
        }
        guard let payload = Self.open(packet, header: header.payload, number: header.number, keys: &keys) else { return }
        if isUpdate {
            // The client's update, or its answer to the server's.
            receivePhase.toggle()
            receiveSecret = receiveSecret!.quicUpdated
            spaces[2].receiveKeys = nextReceiveKeys
            nextReceiveKeys = QUICPacketKeys(secret: receiveSecret!.quicUpdated)
            if sendPhase != receivePhase { updateKeys() }
        }
        receivedPacketCount += 1
        if level == 2 { firstFullNumber = min(firstFullNumber, header.number) }
        guard !spaces[level].received.contains(header.number) else { return }
        spaces[level].received.insert(header.number..<(header.number + 1))
        do {
            if try receiveFrames(payload, level: level, now: now) {
                spaces[level].owedPacketCount += 1
                if spaces[level].owedSince == .max { spaces[level].owedSince = now }
                if level < 2 || spaces[level].owedPacketCount >= options.acknowledgedPacketCount { spaces[level].owesAcknowledgement = true }
            }
        } catch {
            violations.append("Frames that don't parse at level \(level): \(hex(payload.prefix(64)))")
        }
    }

    /// Removes header protection from a packet and reads its number.
    package static func unmask(
        _ packet: inout [UInt8], numberOffset: Int, expected: UInt64, protection: inout QUICHeaderProtection
    ) -> (payload: Int, number: UInt64)? {
        guard packet.count >= numberOffset + 20 else { return nil }
        let mask = protection.mask(sample: packet.span.bytes.extracting((numberOffset + 4)..<(numberOffset + 20)))
        packet[0] ^= UInt8(truncatingIfNeeded: mask) & (packet[0] & 0x80 == 0 ? 0x1F : 0x0F)
        let count = Int(packet[0] & 3) + 1
        var truncated: UInt64 = 0
        for index in 0..<count {
            packet[numberOffset + index] ^= UInt8(truncatingIfNeeded: mask >> UInt64(8 * (index + 1)))
            truncated = truncated << 8 | UInt64(packet[numberOffset + index])
        }
        return (numberOffset + count, QUICPacket.decodeNumber(truncated, byteCount: count, expected: expected))
    }

    package static func open(_ packet: [UInt8], header: Int, number: UInt64, keys: inout QUICPacketKeys) -> [UInt8]? {
        var packet = packet
        let end = packet.count - 16
        var raw = packet.mutableBytes
        guard withPacketParts(&raw, header: header, end: end, { header, payload, tag in
            keys.open(&payload, number: number, header: header, tag: tag)
        }) else { return nil }
        return Array(packet[header..<end])
    }

    private func receiveFrames(_ payload: [UInt8], level: Int, now: UInt64) throws -> Bool {
        var reader = AlignedBytesReader(payload.span)
        var wantsAnswer = false
        while !reader.isAtEnd {
            let type = try reader.read(.quic)
            if type != 0 { frameTypes[level].insert(type) }
            if type != 0, type != 2, type != 0x1C, type != 0x1D { wantsAnswer = true }
            if level < 2, ![0, 1, 2, 6, 0x1C].contains(type) { violations.append("Frame \(type) at level \(level)") }
            // RFC 9000, 12.4 and 12.5.
            // (0x24, 0x30, and 0x31 may be there; this client promises not to.)
            if isReadingEarly, [2, 3, 6, 7, 0x19, 0x1B, 0x1E, 0x24, 0x30, 0x31].contains(type) { violations.append("Frame \(type) in a 0-RTT packet") }
            switch type {
            case 0x00, 0x01: break
            case 0x02:
                let largest = try reader.read(.quic)
                _ = try reader.read(.quic)
                let count = try reader.read(.quic)
                var low = try largest - reader.read(.quic)
                if largest >= spaces[level].nextNumber { violations.append("Acknowledged \(largest), never sent") }
                var ranges = [low...largest]
                for _ in 0..<count {
                    let high = try low - reader.read(.quic) - 2
                    low = try high - reader.read(.quic)
                    ranges.append(low...high)
                }
                acknowledge(ranges, level: level)
            case 0x04:
                let (id, code, size) = try (reader.read(.quic), reader.read(.quic), reader.read(.quic))
                receiveReset(id, code: code, finalSize: Int(size), reliableSize: 0)
            case 0x24:
                let (id, code, size, reliable) = try (reader.read(.quic), reader.read(.quic), reader.read(.quic), reader.read(.quic))
                if !ownParameters.allowsResetStreamAt { violations.append("A RESET_STREAM_AT that wasn't offered") }
                receiveReset(id, code: code, finalSize: Int(size), reliableSize: Int(reliable))
            case 0x30, 0x31:
                let start = reader.byteOffset - 1
                let count = type == 0x31 ? try Int(reader.read(.quic)) : reader.remainingByteCount
                try receivedDatagrams.append([UInt8](copying: reader.readSection(byteCount: count).span))
                if reader.byteOffset - start > Int(ownParameters.maximumDatagramFrameSize) { violations.append("A DATAGRAM frame of \(reader.byteOffset - start) bytes") }
            case 0x05:
                let (id, code) = try (reader.read(.quic), reader.read(.quic))
                // (It may come before the first bytes of a stream of the client's, and open it.)
                if id & 3 == 0, streams[id] == nil { streams[id] = newStream(id) }
                streams[id]?.stopCode = code
                if let (code, size) = streams[id]?.sentReset {
                    inject(Self.reset(id, code: code, finalSize: UInt64(size), reliableSize: nil)) // Its end is known: nothing more has to arrive.
                    break
                }
                guard let size = streams[id]?.queued else { break } // Its frames were injected: the test answers.
                (streams[id]!.outgoing, streams[id]!.isFinished) = (Array(streams[id]!.outgoing.prefix(size)), false)
                var reset: [UInt8] = [0x04]
                for value in [id, code, UInt64(size)] {
                    reset.append(value, as: .quic)
                }
                inject(reset)
            case 0x06:
                let (offset, count) = try (Int(reader.read(.quic)), Int(reader.read(.quic)))
                let data = try [UInt8](copying: reader.readSection(byteCount: count).span)
                Self.place(data, at: offset, in: &spaces[level].cryptoIn)
                spaces[level].cryptoReceived.insert(UInt64(offset)..<UInt64(offset + count))
                try advanceHandshake(level)
            case 0x08...0x0F:
                let id = try reader.read(.quic)
                let offset = type & 4 != 0 ? try Int(reader.read(.quic)) : 0
                let count = type & 2 != 0 ? try Int(reader.read(.quic)) : reader.remainingByteCount
                let data = try [UInt8](copying: reader.readSection(byteCount: count).span)
                receiveStream(id, data, offset, isFinal: type & 1 != 0)
            case 0x10: connectionSendLimit = try max(connectionSendLimit, reader.read(.quic))
            case 0x11:
                let (id, limit) = try (reader.read(.quic), reader.read(.quic))
                if let old = streams[id]?.sendLimit { streams[id]!.sendLimit = max(old, limit) }
            case 0x12, 0x13: streamLimits[Int(type & 1)] = try max(streamLimits[Int(type & 1)], reader.read(.quic))
            case 0x14, 0x16, 0x17: _ = try reader.read(.quic)
            case 0x15: _ = try (reader.read(.quic), reader.read(.quic))
            case 0x19: try retiredConnectionIDs.append(reader.read(.quic))
            case 0x1B: try pathResponses.append([UInt8](copying: reader.readSection(byteCount: 8).span))
            case 0x1C, 0x1D:
                let code = try reader.read(.quic)
                if type == 0x1C { _ = try reader.read(.quic) }
                let reason = try [UInt8](copying: reader.readSection(byteCount: Int(reader.read(.quic))).span)
                closed = (type, code, reason)
            default: throw BytesError.invalidValue
            }
        }
        return wantsAnswer
    }

    /// Copies `bytes` into `data` at `offset`, zeros before it if it isn't that long yet.
    private static func place(_ bytes: [UInt8], at offset: Int, in data: inout [UInt8]) {
        if offset == data.count {
            data += bytes
        } else {
            if data.count < offset + bytes.count { data += [UInt8](repeating: 0, count: offset + bytes.count - data.count) }
            data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }

    private func raiseLimit() {
        guard Int(connectionReceiveLimit) - Int(connectionReceived) < options.connectionWindow / 2 else { return }
        connectionReceiveLimit = connectionReceived + UInt64(options.connectionWindow)
        var frame: [UInt8] = [0x10]
        frame.append(connectionReceiveLimit, as: .quic)
        inject(frame)
    }

    private func receiveStream(_ id: UInt64, _ data: [UInt8], _ offset: Int, isFinal: Bool) {
        var stream = Stream()
        swap(&stream, &streams[id, default: newStream(id)])
        let highest = stream.countedByteCount
        stream.countedByteCount = max(highest, offset + data.count)
        Self.place(data, at: offset, in: &stream.received)
        stream.ranges.insert(UInt64(offset)..<UInt64(offset + data.count))
        if isFinal { stream.finalSize = offset + data.count }
        connectionReceived += UInt64(stream.countedByteCount - highest)
        if stream.received.count > Int(stream.receiveLimit) { violations.append("Stream \(id) past its limit") }
        if connectionReceived > connectionReceiveLimit { violations.append("Data past the connection's limit") }
        if !options.frozenStreams.contains(id), Int(stream.receiveLimit) - stream.received.count < options.streamWindow / 2 {
            stream.receiveLimit = UInt64(stream.received.count + options.streamWindow)
            var frame: [UInt8] = [0x11]
            frame.append(id, as: .quic)
            frame.append(stream.receiveLimit, as: .quic)
            inject(frame)
        }
        raiseLimit()
        swap(&stream, &streams[id]!)
    }

    // MARK: - TLS

    private func advanceHandshake(_ level: Int) throws {
        guard let first = spaces[level].cryptoReceived.first, first.lowerBound == 0 else { return }
        let message = Array(spaces[level].cryptoIn.prefix(Int(first.upperBound)).dropFirst(level == 0 ? firstHelloByteCount : 0))
        guard message.count >= 4, message.count >= 4 + Int(message[1]) << 16 + Int(message[2]) << 8 + Int(message[3]) else { return }
        if level == 0, spaces[1].sendKeys == nil {
            if options.asksAgain, firstHelloByteCount == 0 {
                firstHelloByteCount = message.count
                try queueCrypto(tls.helloRetryRequest(for: message), level: 0)
                return
            }
            let offer = try TestServer.Offer(message)
            let offered = offer[57]!
            clientParameters = try QUICTransportParameters(offered.span.bytes)
            encodedClientParameters = offered
            streamLimits = [clientParameters!.initialMaximumStreamsBidirectional, clientParameters!.initialMaximumStreamsUnidirectional]
            connectionSendLimit = clientParameters!.initialMaximumData
            var parameters = QUICTransportParameters()
            parameters.originalDestinationConnectionID = QUICConnectionID(originalDestination!.span.bytes)
            parameters.initialSourceConnectionID = Self.id(connectionID)
            if options.retryToken != nil { parameters.retrySourceConnectionID = Self.id(options.retryConnectionID) }
            parameters.initialMaximumData = UInt64(options.connectionWindow)
            parameters.initialMaximumStreamDataBidirectionalRemote = UInt64(options.streamWindow)
            parameters.initialMaximumStreamDataUnidirectional = UInt64(options.streamWindow)
            parameters.initialMaximumStreamsBidirectional = 100
            parameters.initialMaximumStreamsUnidirectional = 3
            options.editParameters?(&parameters)
            ownParameters = parameters
            connectionReceiveLimit = parameters.initialMaximumData
            var encoded = parameters.encoded
            options.editEncodedParameters?(&encoded)
            tls.options.transportParameters = encoded
            try queueCrypto(tls.serverHello(for: message), level: 0)
            if options.acceptsEarlyData, tls.resumed != nil, firstHelloByteCount == 0, offer[42] == [] {
                tls.options.earlyDataAnswer = []
                (earlyKeys, earlyHeader) = (QUICPacketKeys(secret: tls.clientEarly!), QUICHeaderProtection(secret: tls.clientEarly!))
            }
            queueCrypto(Array(tls.flight().joined()), level: 1)
            spaces[1].setKeys(receive: tls.clientHandshake!, send: tls.serverHandshake!)
            (receiveSecret, sendSecret) = (tls.clientApplication!, tls.serverApplication!)
            spaces[2].setKeys(receive: receiveSecret!, send: sendSecret!)
            nextReceiveKeys = QUICPacketKeys(secret: receiveSecret!.quicUpdated)
        } else if level == 1, !isHandshakeComplete {
            guard tls.accepts(message) else {
                violations.append("A Finished that doesn't match")
                return
            }
            isHandshakeComplete = true
            tls.finish(with: message)
            if options.confirmsHandshake { inject([0x1E]) }
        }
    }

    /// Gives the client a ticket, once the handshake is complete, and returns what to know it by later.
    package func give(_ ticket: TestServer.Ticket) -> TestSession {
        queueCrypto(ticket.message, level: 2)
        return tls.session(ticket)
    }

    private static func id(_ bytes: [UInt8]) -> QUICConnectionID { QUICConnectionID(bytes.span.bytes) }

    private func queueCrypto(_ bytes: [UInt8], level: Int) {
        let start = spaces[level].cryptoOut.count
        spaces[level].cryptoOut += bytes
        for offset in stride(from: start, to: start + bytes.count, by: options.cryptoFrameByteCount) where level > 0 || offset < options.helloByteCount {
            spaces[level].queue.append(.crypto(level: level, offset..<min(offset + options.cryptoFrameByteCount, start + bytes.count)))
        }
    }

    // MARK: - Loss

    private func acknowledge(_ ranges: [ClosedRange<UInt64>], level: Int) {
        for number in spaces[level].sent.keys where ranges.contains(where: { $0.contains(number) }) {
            spaces[level].sent[number] = nil
        }
        let largest = ranges[0].upperBound
        if level == 2 { largestAcknowledged = max(largestAcknowledged ?? 0, largest) }
        lose(level) { number, _ in number + 3 <= largest }
    }

    private func lose(_ level: Int, _ isLost: (UInt64, Sent) -> Bool) {
        for (number, sent) in spaces[level].sent.sorted(by: { $0.key > $1.key }) where isLost(number, sent) {
            spaces[level].sent[number] = nil
            spaces[level].queue.insert(contentsOf: sent.frames, at: 0)
            lostPacketCount += 1
        }
    }

    package var nextTimeout: UInt64? {
        let oldest = spaces.compactMap { $0.sent.values.map(\.time).min() }.min()
        let ack = spaces[2].owedSince == .max ? UInt64.max : spaces[2].owedSince + options.acknowledgementDelay
        let time = min(ack, oldest.map { $0 + options.retransmissionTimeout } ?? .max)
        return time == .max ? nil : time
    }

    package func timeout(now: UInt64) {
        if spaces[2].owedSince != .max, spaces[2].owedSince + options.acknowledgementDelay <= now { spaces[2].owesAcknowledgement = true }
        for level in 0..<3 {
            lose(level) { [timeout = options.retransmissionTimeout] _, sent in sent.time + timeout <= now }
        }
    }

    // MARK: - Datagrams out

    package func nextDatagram(now: UInt64) -> [UInt8]? {
        if !datagrams.isEmpty { return datagrams.removeFirst() }
        var datagram: [UInt8] = []
        for level in 0..<3 where spaces[level].sendKeys != nil {
            let room = options.datagramByteCount - datagram.count - 60
            guard room > 100, let (payload, frames) = nextPayload(level, room: room) else { continue }
            var padded = payload
            if level == 0 { padded += [UInt8](repeating: 0, count: max(0, 1100 - payload.count)) }
            let number = spaces[level].nextNumber
            datagram += packet(padded, level: level)
            if !frames.isEmpty { spaces[level].sent[number] = Sent(time: now, frames: frames) }
            if level == 2 { break }
        }
        return datagram.isEmpty ? nil : datagram
    }

    private func nextPayload(_ level: Int, room: Int) -> ([UInt8], [ServerFrame])? {
        var payload: [UInt8] = [], frames: [ServerFrame] = []
        if spaces[level].owesAcknowledgement {
            spaces[level].owesAcknowledgement = false
            (spaces[level].owedPacketCount, spaces[level].owedSince) = (0, .max)
            payload += Self.acknowledgement(spaces[level].received)
        }
        guard level < 2 || isHandshakeComplete || !options.confirmsHandshake, spaces[level].sent.count < options.maximumInFlight else {
            return payload.isEmpty ? nil : (payload, frames)
        }
        if level == 2 { queueStreams(room: room) }
        while let frame = spaces[level].queue.first {
            let bytes = encoded(frame)
            guard payload.isEmpty || payload.count + bytes.count <= room else { break }
            if case .raw = frame, !frames.isEmpty { break } // In a packet of its own.
            payload += bytes
            frames.append(frame)
            spaces[level].queue.removeFirst()
            if case .raw = frame { break }
        }
        return payload.isEmpty ? nil : (payload, frames)
    }

    package static func acknowledgement(_ received: NumberRanges) -> [UInt8] {
        let ranges = received.ranges.reversed().prefix(32)
        guard let first = ranges.first else { return [] }
        var frame: [UInt8] = [0x02]
        frame.append(first.upperBound - 1, as: .quic)
        frame.append(0, as: .quic)
        frame.append(UInt64(ranges.count - 1), as: .quic)
        frame.append(first.upperBound - 1 - first.lowerBound, as: .quic)
        var previous = first
        for range in ranges.dropFirst() {
            frame.append(previous.lowerBound - range.upperBound - 1, as: .quic)
            frame.append(range.upperBound - 1 - range.lowerBound, as: .quic)
            previous = range
        }
        return frame
    }

    /// Queues the next piece of each stream with something to send, as the client's limits allow.
    private func queueStreams(room: Int) {
        guard spaces[2].queue.count < 4 else { return }
        for id in streams.keys.sorted() {
            guard var stream = streams[id], id & 3 != 2 else { continue }
            let allowed = min(Int(stream.sendLimit) - stream.queued, Int(connectionSendLimit - connectionSent))
            let count = min(stream.outgoing.count - stream.queued, allowed, room - 30)
            let isFinal = stream.isFinished && !stream.isEndQueued && stream.queued + max(0, count) == stream.outgoing.count
            guard count > 0 || isFinal else { continue }
            let range = stream.queued..<(stream.queued + max(0, count))
            spaces[2].queue.append(.stream(id, range, isFinal: isFinal))
            stream.queued = range.upperBound
            stream.isEndQueued = stream.isEndQueued || isFinal
            connectionSent += UInt64(range.count)
            streams[id] = nil // Its arrays aren't shared while it's changed.
            streams[id] = stream
        }
    }

    private func encoded(_ frame: ServerFrame) -> [UInt8] {
        switch frame {
        case let .raw(bytes): bytes
        case let .crypto(level, range): Self.crypto(Array(spaces[level].cryptoOut[range]), at: range.lowerBound)
        case let .stream(id, range, isFinal):
            Self.stream(id, streams[id]!.outgoing[range], at: UInt64(range.lowerBound), isFinal: isFinal)
        }
    }

    package static func crypto(_ bytes: [UInt8], at offset: Int) -> [UInt8] {
        var frame: [UInt8] = [0x06]
        frame.append(UInt64(offset), as: .quic)
        frame.append(UInt64(bytes.count), as: .quic)
        return frame + bytes
    }

    package static func stream(_ id: UInt64, _ bytes: some Collection<UInt8>, at offset: UInt64, isFinal: Bool = false) -> [UInt8] {
        var frame: [UInt8] = [0x0E | (isFinal ? 1 : 0)]
        frame.append(id, as: .quic)
        frame.append(offset, as: .quic)
        frame.append(UInt64(bytes.count), as: .quic)
        frame.append(contentsOf: bytes)
        return frame
    }

    /// A packet with these frames, its number the next one; `editHeader` changes its first byte before it's protected.
    package func packet(_ payload: [UInt8], level: Int, editFirstByte: (UInt8) -> UInt8 = { $0 }) -> [UInt8] {
        let number = spaces[level].nextNumber
        spaces[level].nextNumber += 1
        var header: [UInt8]
        if level == 2 {
            header = [0x43 | (sendPhase ? 4 : 0)] + clientID
        } else {
            header = [level == 0 ? 0xC3 : 0xE3, 0, 0, 0, 1, UInt8(clientID.count)] + clientID + [UInt8(connectionID.count)] + connectionID
            if level == 0 { header.append(0) }
            let length = 4 + payload.count + 16
            header += [0x40 | UInt8(length >> 8), UInt8(truncatingIfNeeded: length)]
        }
        header[0] = editFirstByte(header[0])
        var keys = spaces[level].sendKeys!, protection = spaces[level].sendHeader!
        return Self.seal(payload, header: header, number: number, keys: &keys, protection: &protection)
    }

    /// Protects a packet whose number goes in the 4 bytes after `header`.
    package static func seal(
        _ payload: [UInt8], header: [UInt8], number: UInt64, keys: inout QUICPacketKeys, protection: inout QUICHeaderProtection
    ) -> [UInt8] {
        let numberOffset = header.count
        let header = header + (0..<4).map { UInt8(truncatingIfNeeded: number >> UInt64(24 - 8 * $0)) }
        var packet = header + payload
        let tag = packet.withUnsafeMutableBytes { bytes in
            var body = MutableRawSpan(_unsafeStart: bytes.baseAddress! + header.count, byteCount: payload.count)
            return keys.seal(&body, number: number, header: header.span.bytes)
        }
        packet += tag.bytes
        let mask = protection.mask(sample: packet.span.bytes.extracting((numberOffset + 4)..<(numberOffset + 20)))
        packet[0] ^= UInt8(truncatingIfNeeded: mask) & (packet[0] & 0x80 == 0 ? 0x1F : 0x0F)
        for index in 0..<4 {
            packet[numberOffset + index] ^= UInt8(truncatingIfNeeded: mask >> UInt64(8 * (index + 1)))
        }
        return packet
    }
}
