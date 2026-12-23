package import Bytes

/// QUIC version 1's packet formats (RFC 9000, 17), and their types.
package enum QUICPacket {
    package static var version: UInt32 { 1 }
    /// The smallest datagram an Initial packet may be in (RFC 9000, 14.1).
    package static var minimumInitialDatagram: Int { 1200 }
    package static var tagByteCount: Int { 16 }

    package enum LongType: UInt8, Sendable {
        case initial = 0, zeroRTT = 1, handshake = 2, retry = 3
    }

    /// A long header, up to the packet number (or a Retry's token, or a Version Negotiation packet's versions).
    package struct LongHeader: ~Escapable {
        /// 0 for version negotiation.
        package let version: UInt32
        package let firstByte: UInt8
        package let destination: RawSpan
        package let source: RawSpan
        /// An Initial packet's token; empty in others.
        package var token = RawSpan()
        /// Where the packet number is, or what follows the connection IDs in Retry and Version Negotiation packets.
        package var numberOffset = 0
        /// Where the packet ends.
        package var end: Int

        package var type: LongType { LongType(rawValue: firstByte >> 4 & 3)! } // Two bits: always one of the four.

        /// - Throws: `BytesError` for anything that isn't a whole packet. Of another version's, only the IDs are read.
        @_lifetime(copy datagram)
        package init(_ datagram: RawSpan) throws(BytesError) {
            var reader = AlignedBytesReader(datagram)
            firstByte = try reader.read(UInt8.self)
            version = try reader.read(Byte4.self, .bigEndian)
            let destinationCount = try Int(reader.read(UInt8.self))
            destination = try reader.readSection(byteCount: destinationCount).span
            let sourceCount = try Int(reader.read(UInt8.self))
            source = try reader.readSection(byteCount: sourceCount).span
            end = datagram.byteCount
            numberOffset = reader.byteOffset
            guard version == QUICPacket.version else { return }
            guard destinationCount <= QUICConnectionID.maximumByteCount, sourceCount <= QUICConnectionID.maximumByteCount else { throw .invalidValue }
            let type = LongType(rawValue: firstByte >> 4 & 3)!
            guard type != .retry else { return }
            if type == .initial { token = try reader.readSection(byteCount: Int(clamping: reader.read(.quic))).span }
            let count = try Int(clamping: reader.read(.quic))
            guard count <= reader.remainingByteCount else { throw .insufficientData }
            numberOffset = reader.byteOffset
            end = numberOffset &+ count
        }
    }

    /// The packet number whose low bits these are, by the largest received (RFC 9000, A.3).
    ///
    /// - Parameters:
    ///   - truncated: The bits sent.
    ///   - byteCount: How many bytes of them, 1 to 4.
    ///   - expected: One more than the largest number received, or 0.
    @inline(__always)
    package static func decodeNumber(_ truncated: UInt64, byteCount: Int, expected: UInt64) -> UInt64 {
        let window = UInt64(1) &<< UInt64(8 &* byteCount), half = window / 2
        let candidate = (expected & ~(window &- 1)) | truncated
        if candidate &+ half <= expected, candidate < (1 << 62) &- window { return candidate &+ window }
        if candidate > expected &+ half, candidate >= window { return candidate &- window }
        return candidate
    }

    /// The bytes a packet number needs: twice what's unacknowledged fits (RFC 9000, A.2).
    ///
    /// - Parameters:
    ///   - number: The packet's number.
    ///   - unacknowledged: The first number not known to have arrived: one more than the largest acknowledged, or 0.
    package static func numberByteCount(_ number: UInt64, unacknowledged: UInt64) -> Int {
        switch (number &- unacknowledged &+ 1) &* 2 {
        case ..<(1 << 8): 1
        case ..<(1 << 16): 2
        case ..<(1 << 24): 3
        default: 4
        }
    }
}

/// The parts of a packet in one buffer, each on its own: the header stays readable while the payload changes.
///
/// - Parameters:
///   - packet: The packet.
///   - header: The header's length; the payload follows, then the tag.
///   - end: The payload's end.
@inline(__always)
package func withPacketParts<R>(
    _ packet: inout MutableRawSpan, header: Int, end: Int, _ body: (_ header: RawSpan, _ payload: inout MutableRawSpan, _ tag: RawSpan) -> R
) -> R {
    precondition(header >= 0 && header <= end && end <= packet.byteCount, "Parts outside a packet")
    return packet.withUnsafeMutableBytes { bytes in
        // Unsafe: three spans of one buffer. Safe: they don't overlap, they're within it (checked above), and none
        // outlives this closure.
        let start = bytes.baseAddress!
        let headerBytes = unsafe RawSpan(_unsafeStart: start, byteCount: header)
        var payload = unsafe MutableRawSpan(_unsafeStart: start + header, byteCount: end &- header)
        let tag = unsafe RawSpan(_unsafeStart: start + end, byteCount: bytes.count &- end)
        return body(headerBytes, &payload, tag)
    }
}

extension MutableRawSpan {
    /// PADDING frames: zeros.
    mutating func fillWithZeros(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        var padding = _mutatingExtracting(range)
        padding.withUnsafeMutableBytes { bytes in
            // Unsafe: writes the span's own bytes.
            _ = unsafe bytes.initializeMemory(as: UInt8.self, repeating: 0)
        }
    }
}
