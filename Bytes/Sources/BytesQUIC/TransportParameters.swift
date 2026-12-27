import Bytes

/// Transport parameters (RFC 9000, 18), as one side sends them. A parameter that wasn't sent has its default.
package struct QUICTransportParameters: Equatable, Sendable {
    package enum Identifier {
        package static var originalDestinationConnectionID: UInt64 { 0x00 }
        package static var maximumIdleTimeout: UInt64 { 0x01 }
        package static var statelessResetToken: UInt64 { 0x02 }
        package static var maximumUDPPayloadSize: UInt64 { 0x03 }
        package static var initialMaximumData: UInt64 { 0x04 }
        package static var initialMaximumStreamDataBidirectionalLocal: UInt64 { 0x05 }
        package static var initialMaximumStreamDataBidirectionalRemote: UInt64 { 0x06 }
        package static var initialMaximumStreamDataUnidirectional: UInt64 { 0x07 }
        package static var initialMaximumStreamsBidirectional: UInt64 { 0x08 }
        package static var initialMaximumStreamsUnidirectional: UInt64 { 0x09 }
        package static var acknowledgementDelayExponent: UInt64 { 0x0A }
        package static var maximumAcknowledgementDelay: UInt64 { 0x0B }
        package static var disableActiveMigration: UInt64 { 0x0C }
        package static var preferredAddress: UInt64 { 0x0D }
        package static var activeConnectionIDLimit: UInt64 { 0x0E }
        package static var initialSourceConnectionID: UInt64 { 0x0F }
        package static var retrySourceConnectionID: UInt64 { 0x10 }
        /// RFC 9221.
        package static var maximumDatagramFrameSize: UInt64 { 0x20 }
        /// draft-ietf-quic-reliable-stream-reset, from -08 on and before.
        package static var resetStreamAt: UInt64 { 0x1D }
        package static var resetStreamAtDraft07: UInt64 { 0x17_F758_6D2C_B571 }
    }

    package var originalDestinationConnectionID: QUICConnectionID?
    package var initialSourceConnectionID: QUICConnectionID?
    package var retrySourceConnectionID: QUICConnectionID?
    package var statelessResetToken: SIMD16<UInt8>?
    /// In milliseconds; 0 for none.
    package var maximumIdleTimeout: UInt64 = 0
    package var maximumUDPPayloadSize: UInt64 = 65527
    package var initialMaximumData: UInt64 = 0
    /// For streams the sender of the parameters opens.
    package var initialMaximumStreamDataBidirectionalLocal: UInt64 = 0
    /// For streams its peer opens.
    package var initialMaximumStreamDataBidirectionalRemote: UInt64 = 0
    package var initialMaximumStreamDataUnidirectional: UInt64 = 0
    package var initialMaximumStreamsBidirectional: UInt64 = 0
    package var initialMaximumStreamsUnidirectional: UInt64 = 0
    package var acknowledgementDelayExponent: UInt64 = 3
    /// In milliseconds.
    package var maximumAcknowledgementDelay: UInt64 = 25
    package var disablesActiveMigration = false
    package var activeConnectionIDLimit: UInt64 = 2
    /// The connection ID that came with a preferred address: sequence number 1, whether or not the address is used.
    package var preferredConnectionID: QUICConnectionID?
    package var preferredResetToken: SIMD16<UInt8>?
    /// The largest DATAGRAM frame taken, all of it; 0 for none.
    package var maximumDatagramFrameSize: UInt64 = 0
    /// Whether RESET_STREAM_AT is understood, and by which parameters it was said.
    package var reliableResets: QUICReliableResets = []
    package var allowsResetStreamAt: Bool { !reliableResets.isEmpty }

    package init() {}

    /// The most streams of a kind a connection can have: an ID is at most 2⁶² − 1, its low two bits the kind.
    package static var maximumStreamCount: UInt64 { 1 << 60 }

    // MARK: Writing

    package var encoded: [UInt8] {
        var bytes: [UInt8] = []
        func number(_ identifier: UInt64, _ value: UInt64, default ordinary: UInt64 = 0) {
            guard value != ordinary, let count = QUICVarint.quic.byteCount(of: value) else { return }
            bytes.append(identifier, as: .quic)
            bytes.append(UInt64(count), as: .quic)
            bytes.append(value, as: .quic)
        }
        func connectionID(_ identifier: UInt64, _ value: QUICConnectionID?) {
            guard let value else { return }
            bytes.append(identifier, as: .quic)
            bytes.append(UInt64(value.count), as: .quic)
            bytes.append(copying: value.bytes)
        }
        connectionID(Identifier.originalDestinationConnectionID, originalDestinationConnectionID)
        number(Identifier.maximumIdleTimeout, maximumIdleTimeout)
        if let token = statelessResetToken {
            bytes.append(Identifier.statelessResetToken, as: .quic)
            bytes.append(16, as: .quic)
            for index in 0..<16 {
                bytes.append(token[index])
            }
        }
        number(Identifier.maximumUDPPayloadSize, maximumUDPPayloadSize, default: 65527)
        number(Identifier.initialMaximumData, initialMaximumData)
        number(Identifier.initialMaximumStreamDataBidirectionalLocal, initialMaximumStreamDataBidirectionalLocal)
        number(Identifier.initialMaximumStreamDataBidirectionalRemote, initialMaximumStreamDataBidirectionalRemote)
        number(Identifier.initialMaximumStreamDataUnidirectional, initialMaximumStreamDataUnidirectional)
        number(Identifier.initialMaximumStreamsBidirectional, initialMaximumStreamsBidirectional)
        number(Identifier.initialMaximumStreamsUnidirectional, initialMaximumStreamsUnidirectional)
        number(Identifier.acknowledgementDelayExponent, acknowledgementDelayExponent, default: 3)
        number(Identifier.maximumAcknowledgementDelay, maximumAcknowledgementDelay, default: 25)
        if disablesActiveMigration {
            bytes.append(Identifier.disableActiveMigration, as: .quic)
            bytes.append(0, as: .quic)
        }
        number(Identifier.activeConnectionIDLimit, activeConnectionIDLimit, default: 2)
        connectionID(Identifier.initialSourceConnectionID, initialSourceConnectionID)
        connectionID(Identifier.retrySourceConnectionID, retrySourceConnectionID)
        number(Identifier.maximumDatagramFrameSize, maximumDatagramFrameSize)
        for (reset, identifier) in Self.resetIdentifiers where reliableResets.contains(reset) {
            bytes.append(identifier, as: .quic)
            bytes.append(0, as: .quic)
        }
        return bytes
    }

    private static var resetIdentifiers: [(QUICReliableResets, UInt64)] {
        [(.current, Identifier.resetStreamAt), (.draft07, Identifier.resetStreamAtDraft07)]
    }

    // MARK: Reading

    /// Reads and checks parameters: each at most once, its length its value's, its value in its range.
    ///
    /// - Throws: `.transportParameterError`.
    package init(_ bytes: RawSpan) throws(QUICTransportErrorCode) {
        var seen: [UInt64] = []
        var reader = AlignedBytesReader(bytes)
        while !reader.isAtEnd {
            do throws(BytesError) {
                let identifier = try reader.read(.quic)
                let section = try reader.readSection(byteCount: Int(clamping: reader.read(.quic)))
                // (64 is a local limit, which bounds the search.)
                guard !seen.contains(identifier), seen.count < 64 else { throw .invalidValue }
                seen.append(identifier)
                try read(identifier, section.span)
            } catch {
                throw .transportParameterError
            }
        }
    }

    private mutating func read(_ identifier: UInt64, _ value: RawSpan) throws(BytesError) {
        switch identifier {
        case Identifier.originalDestinationConnectionID: originalDestinationConnectionID = try Self.connectionID(value)
        case Identifier.initialSourceConnectionID: initialSourceConnectionID = try Self.connectionID(value)
        case Identifier.retrySourceConnectionID: retrySourceConnectionID = try Self.connectionID(value)
        case Identifier.statelessResetToken:
            guard value.byteCount == 16 else { throw .invalidValue }
            statelessResetToken = value.load(fromByteOffset: 0, as: SIMD16<UInt8>.self)
        case Identifier.maximumIdleTimeout: maximumIdleTimeout = try Self.number(value)
        case Identifier.maximumUDPPayloadSize: maximumUDPPayloadSize = try Self.number(value, in: 1200...QUICVarint.maxValue)
        case Identifier.initialMaximumData: initialMaximumData = try Self.number(value)
        case Identifier.initialMaximumStreamDataBidirectionalLocal: initialMaximumStreamDataBidirectionalLocal = try Self.number(value)
        case Identifier.initialMaximumStreamDataBidirectionalRemote: initialMaximumStreamDataBidirectionalRemote = try Self.number(value)
        case Identifier.initialMaximumStreamDataUnidirectional: initialMaximumStreamDataUnidirectional = try Self.number(value)
        case Identifier.initialMaximumStreamsBidirectional:
            initialMaximumStreamsBidirectional = try Self.number(value, in: 0...Self.maximumStreamCount)
        case Identifier.initialMaximumStreamsUnidirectional:
            initialMaximumStreamsUnidirectional = try Self.number(value, in: 0...Self.maximumStreamCount)
        case Identifier.acknowledgementDelayExponent: acknowledgementDelayExponent = try Self.number(value, in: 0...20)
        case Identifier.maximumAcknowledgementDelay: maximumAcknowledgementDelay = try Self.number(value, in: 0...((1 << 14) - 1))
        case Identifier.disableActiveMigration:
            guard value.isEmpty else { throw .invalidValue }
            disablesActiveMigration = true
        case Identifier.preferredAddress:
            // IPv4 and IPv6 addresses and ports, a connection ID (not empty), and its reset token. Never used: no migration.
            guard value.byteCount >= 25 else { throw .invalidValue }
            let count = Int(value.byte(at: 24))
            guard (1...20).contains(count), value.byteCount == 25 &+ count &+ 16 else { throw .invalidValue }
            preferredConnectionID = QUICConnectionID(value.extracting(25..<(25 &+ count)))
            preferredResetToken = value.load(fromByteOffset: 25 &+ count, as: SIMD16<UInt8>.self)
        case Identifier.activeConnectionIDLimit: activeConnectionIDLimit = try Self.number(value, in: 2...QUICVarint.maxValue)
        case Identifier.maximumDatagramFrameSize: maximumDatagramFrameSize = try Self.number(value)
        case Identifier.resetStreamAt, Identifier.resetStreamAtDraft07:
            guard value.isEmpty else { throw .invalidValue }
            reliableResets.insert(identifier == Identifier.resetStreamAt ? .current : .draft07)
        default: break // Unknown ones, and the ones reserved for that, are ignored.
        }
    }

    private static func number(_ value: RawSpan, in range: ClosedRange<UInt64> = 0...QUICVarint.maxValue) throws(BytesError) -> UInt64 {
        var reader = AlignedBytesReader(value)
        let number = try reader.read(.quic)
        guard reader.isAtEnd, range.contains(number) else { throw .invalidValue }
        return number
    }

    private static func connectionID(_ value: RawSpan) throws(BytesError) -> QUICConnectionID {
        guard value.byteCount <= QUICConnectionID.maximumByteCount else { throw .invalidValue }
        return QUICConnectionID(value)
    }
}
