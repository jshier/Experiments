public import Bytes

/// A frame, as parsed: its fields as values and its payload as views of the bytes (RFC 9113 §6, RFC 9218 §7.1).
/// Padding is removed (and checked); the flow-controlled length of DATA (padding included, §6.1) is reported.
public enum HTTP2Frame: ~Escapable {
    /// DATA: `payload` without padding; `flowControlledByteCount` is the whole frame payload, which counts against flow
    /// control windows.
    case data(stream: HTTP2StreamID, payload: RawSpan, endStream: Bool, flowControlledByteCount: Int)
    /// HEADERS: a field block fragment (HPACK; complete when `endHeaders`, else CONTINUATION frames follow).
    case headers(stream: HTTP2StreamID, fieldBlock: RawSpan, endStream: Bool, endHeaders: Bool, priority: HTTP2Priority?)
    /// HEADERS whose stream must be reset with `error` (RST_STREAM; RFC 9113 §5.4.2), but whose field block must still
    /// be decoded, with the CONTINUATION frames that follow when not `endHeaders`, to keep the HPACK table in step with
    /// the peer's (RFC 9113 §4.3: a receiver that doesn't decode a block loses the connection's compression state).
    /// Decode it and discard its fields: don't act on the request or response. Today, a priority that makes the stream
    /// depend on itself (RFC 9113 §5.3.1: a stream error of type PROTOCOL_ERROR).
    ///
    /// A case of its own rather than a flag on ``headers(stream:fieldBlock:endStream:endHeaders:priority:)``, so it can't
    /// be processed as a request by a caller that doesn't look; one that ignores it altogether leaves the block
    /// undecoded, and its decoder then fails loudly (COMPRESSION_ERROR, or ``HPACKError/unfinishedBlock``) rather than
    /// quietly.
    case rejectedHeaders(stream: HTTP2StreamID, fieldBlock: RawSpan, endHeaders: Bool, error: HTTP2Error)
    /// PRIORITY (deprecated; parsed and checked).
    case priority(stream: HTTP2StreamID, HTTP2Priority)
    /// RST_STREAM.
    case resetStream(stream: HTTP2StreamID, HTTP2ErrorCode)
    /// SETTINGS: an acknowledgment, or settings to read with ``HTTP2SettingsPayload``.
    case settings(HTTP2SettingsPayload)
    /// PUSH_PROMISE.
    case pushPromise(stream: HTTP2StreamID, promisedStream: HTTP2StreamID, fieldBlock: RawSpan, endHeaders: Bool)
    /// PING, with its 8 bytes as a big-endian integer.
    case ping(ack: Bool, opaqueData: UInt64)
    /// GOAWAY.
    case goaway(lastStream: HTTP2StreamID, HTTP2ErrorCode, debugData: RawSpan)
    /// WINDOW_UPDATE (stream 0: the connection's window).
    case windowUpdate(stream: HTTP2StreamID, increment: UInt32)
    /// CONTINUATION: the next fragment of a field block.
    case continuation(stream: HTTP2StreamID, fieldBlock: RawSpan, endHeaders: Bool)
    /// PRIORITY_UPDATE (RFC 9218): a `Priority` field value (Structured Fields) for a stream.
    case priorityUpdate(prioritizedStream: HTTP2StreamID, priorityFieldValue: RawSpan)
    /// A frame type this module doesn't know (RFC 9113 §5.5: ignore it).
    case unknown(type: HTTP2FrameType, flags: HTTP2FrameFlags, stream: HTTP2StreamID, payload: RawSpan)
    /// The bytes end before the frame does.
    case needsMore
}

/// A SETTINGS frame's payload: 6-byte entries, read one at a time.
@frozen
public struct HTTP2SettingsPayload: ~Escapable {
    /// Whether this is an acknowledgment (empty).
    public let isAcknowledgment: Bool
    /// The entries' bytes.
    public let entries: RawSpan

    @inlinable @inline(__always)
    @_lifetime(copy entries)
    init(isAcknowledgment: Bool, entries: RawSpan) {
        self.isAcknowledgment = isAcknowledgment
        self.entries = entries
    }

    /// How many settings.
    @inlinable public var count: Int { entries.byteCount / 6 }

    /// Setting `index`: its identifier and value.
    @inlinable
    public func setting(at index: Int) -> (id: HTTP2SettingID, value: UInt32) {
        let offset = index &* 6
        let id = UInt16(bigEndian: entries.load(fromByteOffset: offset, as: UInt16.self))
        let value = UInt32(bigEndian: entries.load(fromByteOffset: offset &+ 2, as: UInt32.self))
        return (HTTP2SettingID(rawValue: id), value)
    }

    /// Applies every setting to `settings`, in order, checking each (RFC 9113 §6.5.2–3).
    @inlinable
    public func apply(to settings: inout HTTP2Settings) throws(HTTP2Error) {
        for index in 0..<count {
            let (id, value) = setting(at: index)
            try settings.apply(id, value)
        }
    }
}

/// The client connection preface (RFC 9113 §3.4): `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n`, 24 bytes, before the client's
/// first SETTINGS frame.
public enum HTTP2ConnectionPreface {
    /// The preface's bytes.
    public static var bytes: StaticString { "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" }

    /// Whether `bytes` start with the preface: `true`, `false` (not HTTP/2: answer as HTTP/1 or close), or `nil` if
    /// they're a prefix of it so far.
    @inlinable
    public static func matches(_ bytes: RawSpan) -> Bool? {
        let preface = Self.bytes.bytes
        let count = Swift.min(bytes.byteCount, 24)
        guard bytes.extracting(0..<count).bytesEqual(preface.extracting(0..<count)) else { return false }
        return count == 24 ? true : nil
    }
}

/// HTTP/2 frames from bytes (RFC 9113 §4–6): each call parses one frame, checks it as §6 says (sizes, stream 0 or
/// not, padding, field blocks continued only by CONTINUATION on their stream), and returns it as views.
///
/// ```swift
/// var parser = HTTP2FrameParser()
/// switch try parser.next(in: &unread) {
/// case .headers(let stream, let block, let endStream, let endHeaders, _): …
/// case .rejectedHeaders(let stream, let block, let endHeaders, let error): …   // decode the block, discard it, reset the stream
/// case .data(let stream, let payload, let endStream, _): …
/// …
/// }
/// ```
///
/// It checks each frame alone and the CONTINUATION sequence; stream states, flow-control windows, and which side may
/// send what are the connection's to track. It allocates nothing.
@frozen
public struct HTTP2FrameParser: Sendable {
    /// The largest frame payload accepted: the SETTINGS_MAX_FRAME_SIZE this endpoint advertised (16,384 until it says
    /// otherwise).
    public var maximumFrameSize: Int
    /// The stream whose field block a CONTINUATION must continue, or 0.
    @usableFromInline var continuing: UInt32 = 0

    @inlinable
    public init(maximumFrameSize: Int = 16_384) {
        self.maximumFrameSize = maximumFrameSize
    }

    /// The next frame in `bytes`, the unread ones. It's taken from them, also when a stream error is thrown (``HTTP2Error/stream(_:_:)``): reset that stream and go on. (After a
    /// connection error, nothing follows.) Nothing is for ``HTTP2Frame/needsMore``.
    @inlinable
    @_lifetime(copy bytes)
    public mutating func next(in bytes: inout RawSpan) throws(HTTP2Error) -> HTTP2Frame {
        let given = bytes
        var consumed = 0
        do throws(HTTP2Error) {
            let frame = try next(in: given, consumed: &consumed)
            bytes = given.extracting(droppingFirst: consumed)
            return frame
        } catch {
            bytes = given.extracting(droppingFirst: consumed)
            throw error
        }
    }

    /// The next frame in `bytes` (the unconsumed bytes), for whoever keeps count of them.
    ///
    /// - Parameter consumed: Set to the frame's size (header and payload), or 0 for ``HTTP2Frame/needsMore``. Also set
    ///   when a stream error is thrown (``HTTP2Error/stream(_:_:)``): reset that stream and go on after the frame.
    ///   (After a connection error, nothing follows.)
    @inlinable
    @_lifetime(copy bytes)
    public mutating func next(in bytes: RawSpan, consumed: inout Int) throws(HTTP2Error) -> HTTP2Frame {
        consumed = 0
        // The 9-byte header, on the stream's own bytes: `nil` until it's all here. (`try?`: running out is the only
        // error its reads have.)
        var reader = BigEndianBytesReader(bytes)
        guard let (length, type, flags, streamValue) = try? reader.ifComplete(Self.header) else { return .needsMore }
        let stream = HTTP2StreamID(uncheckedRawValue: streamValue)
        guard length <= maximumFrameSize else { throw .connection(.frameSizeError) }
        // The payload whole, or nothing yet. (`try?`: a 24-bit length is never negative.)
        guard var payload = try? reader.readSectionIfComplete(byteCount: length) else { return .needsMore }
        // Before any check: a stream error leaves the connection going, and its caller must skip the frame.
        consumed = reader.byteOffset
        // Inside a field block, only its CONTINUATION frames (§6.10).
        if continuing != 0, type != .continuation || streamValue != continuing { throw .connection(.protocolError) }
        // Fixed-size fields are read after their payload's size is checked, through `field`, which can't run out then.
        switch type {
        case .data:
            guard streamValue != 0 else { throw .connection(.protocolError) }
            return try .data(stream: stream, payload: Self.unpadded(&payload, flags), endStream: flags.contains(.endStream),
                             flowControlledByteCount: length)
        case .headers:
            guard streamValue != 0 else { throw .connection(.protocolError) }
            var content = try BigEndianBytesReader(Self.unpadded(&payload, flags))
            var priority: HTTP2Priority?
            var rejection: HTTP2Error?
            if flags.contains(.priority) {
                guard content.remainingByteCount >= 5 else { throw .connection(.frameSizeError) }
                do throws(HTTP2Error) {
                    priority = try Self.priority(&content, of: stream)
                } catch {
                    // The block is still the HPACK decoder's (§4.3): returned, with the stream's error. (The
                    // priority's 5 bytes were read before the check that threw.)
                    rejection = error
                }
            }
            let endHeaders = flags.contains(.endHeaders)
            if !endHeaders { continuing = streamValue }
            let fieldBlock = content.readRemainingBytes()
            if let rejection {
                return .rejectedHeaders(stream: stream, fieldBlock: fieldBlock, endHeaders: endHeaders, error: rejection)
            }
            return .headers(stream: stream, fieldBlock: fieldBlock, endStream: flags.contains(.endStream), endHeaders: endHeaders,
                            priority: priority)
        case .priority:
            guard streamValue != 0 else { throw .connection(.protocolError) }
            guard length == 5 else { throw .stream(stream, .frameSizeError) }
            return try .priority(stream: stream, Self.priority(&payload, of: stream))
        case .rstStream:
            guard streamValue != 0 else { throw .connection(.protocolError) }
            guard length == 4 else { throw .connection(.frameSizeError) }
            return try .resetStream(stream: stream, HTTP2ErrorCode(rawValue: Self.field(&payload)))
        case .settings:
            guard streamValue == 0 else { throw .connection(.protocolError) }
            let ack = flags.contains(.ack)
            guard ack ? length == 0 : length % 6 == 0 else { throw .connection(.frameSizeError) }
            return .settings(HTTP2SettingsPayload(isAcknowledgment: ack, entries: payload.readRemainingBytes()))
        case .pushPromise:
            guard streamValue != 0 else { throw .connection(.protocolError) }
            var content = try BigEndianBytesReader(Self.unpadded(&payload, flags))
            guard content.remainingByteCount >= 4 else { throw .connection(.frameSizeError) }
            let promised = try Self.streamID(&content)
            let endHeaders = flags.contains(.endHeaders)
            if !endHeaders { continuing = streamValue }
            return .pushPromise(stream: stream, promisedStream: promised, fieldBlock: content.readRemainingBytes(), endHeaders: endHeaders)
        case .ping:
            guard streamValue == 0 else { throw .connection(.protocolError) }
            guard length == 8 else { throw .connection(.frameSizeError) }
            return try .ping(ack: flags.contains(.ack), opaqueData: Self.field(&payload))
        case .goaway:
            guard streamValue == 0 else { throw .connection(.protocolError) }
            guard length >= 8 else { throw .connection(.frameSizeError) }
            return try .goaway(lastStream: Self.streamID(&payload), HTTP2ErrorCode(rawValue: Self.field(&payload)),
                               debugData: payload.readRemainingBytes())
        case .windowUpdate:
            guard length == 4 else { throw .connection(.frameSizeError) }
            let increment: UInt32 = try Self.field(&payload) & 0x7FFF_FFFF
            guard increment != 0 else { throw streamValue == 0 ? .connection(.protocolError) : .stream(stream, .protocolError) }
            return .windowUpdate(stream: stream, increment: increment)
        case .continuation:
            guard continuing != 0 else { throw .connection(.protocolError) }
            let endHeaders = flags.contains(.endHeaders)
            if endHeaders { continuing = 0 }
            return .continuation(stream: stream, fieldBlock: payload.readRemainingBytes(), endHeaders: endHeaders)
        case .priorityUpdate:
            guard streamValue == 0 else { throw .connection(.protocolError) }
            guard length >= 4 else { throw .connection(.frameSizeError) }
            let prioritized = try Self.streamID(&payload)
            guard prioritized.rawValue != 0 else { throw .connection(.protocolError) }
            return .priorityUpdate(prioritizedStream: prioritized, priorityFieldValue: payload.readRemainingBytes())
        default:
            return .unknown(type: type, flags: flags, stream: stream, payload: payload.readRemainingBytes())
        }
    }

    /// The start of the next frame, if it's DATA: for a receiver that takes a frame's payload as it arrives, in pieces,
    /// rather than whole from ``next(in:consumed:)``. The frame's checks are the same, all made here (they need only its
    /// first bytes).
    ///
    /// After ``HTTP2DataFrameStart/begun(_:)``, `consumed` covers the header and the pad length: the content follows, then
    /// the padding, the caller's to count off before the next call.
    public mutating func beginData(in bytes: RawSpan, consumed: inout Int) throws(HTTP2Error) -> HTTP2DataFrameStart {
        consumed = 0
        var reader = BigEndianBytesReader(bytes)
        guard let (length, type, flags, stream) = try? reader.ifComplete(Self.header) else { return .needsMore }
        guard type == .data else { return .otherFrame }
        guard length <= maximumFrameSize else { throw .connection(.frameSizeError) }
        guard continuing == 0, stream != 0 else { throw .connection(.protocolError) }
        var padding = 0, contentByteCount = length
        if flags.contains(.padded) {
            guard length > 0 else { throw .connection(.frameSizeError) }
            guard let byte = try? reader.read(UInt8.self) else { return .needsMore }
            padding = Int(byte)
            contentByteCount = length &- 1 &- padding
            guard contentByteCount >= 0 else { throw .connection(.protocolError) }
        }
        consumed = reader.byteOffset
        return .begun(HTTP2DataFrame(stream: HTTP2StreamID(uncheckedRawValue: stream), contentByteCount: contentByteCount,
                                     paddingByteCount: padding, endStream: flags.contains(.endStream), flowControlledByteCount: length))
    }

    /// A frame header's fields: the payload's length (24 bits), the type, the flags, then R and the 31-bit stream
    /// identifier.
    @inlinable @inline(__always)
    @_lifetime(reader: copy reader)
    static func header(_ reader: inout BigEndianBytesReader) throws(BytesError) -> (Int, HTTP2FrameType, HTTP2FrameFlags, UInt32) {
        try (Int(reader.read(UInt32.self, as: Byte3.self)), reader.read(HTTP2FrameType.self, as: Byte.self),
             reader.read(HTTP2FrameFlags.self, as: Byte.self), reader.read(UInt32.self) & 0x7FFF_FFFF)
    }

    /// A fixed-size field of a payload whose size was checked: FRAME_SIZE_ERROR if it isn't all there (not reached).
    @export(implementation) @inline(__always)
    @_lifetime(reader: copy reader)
    static func field<I: FixedWidthInteger & ConvertibleFromBytes>(_ reader: inout BigEndianBytesReader) throws(HTTP2Error) -> I {
        do throws(BytesError) { return try reader.read(I.self) } catch { throw .connection(.frameSizeError) }
    }

    /// A 31-bit stream identifier after a reserved bit.
    @inlinable @inline(__always)
    @_lifetime(reader: copy reader)
    static func streamID(_ reader: inout BigEndianBytesReader) throws(HTTP2Error) -> HTTP2StreamID {
        try HTTP2StreamID(uncheckedRawValue: field(&reader) & 0x7FFF_FFFF)
    }

    /// A payload's content without its padding (§6.1): the pad length byte first, then content, then that many padding
    /// bytes.
    @inlinable
    @_lifetime(copy payload)
    @_lifetime(payload: copy payload)
    static func unpadded(_ payload: inout BigEndianBytesReader, _ flags: HTTP2FrameFlags) throws(HTTP2Error) -> RawSpan {
        guard flags.contains(.padded) else { return payload.readRemainingBytes() }
        let padding = try Int(field(&payload) as UInt8)
        // Padding that fills or passes the payload (the pad length byte included) is a connection error (§6.1, §6.2).
        guard padding <= payload.remainingByteCount else { throw .connection(.protocolError) }
        // The error isn't reached: `padding` bytes remain after the read.
        return try rethrowing(as: { _ in HTTP2Error.connection(.protocolError) }, on: &payload) { payload throws(BytesError) in
            try payload.read(byteCount: payload.remainingByteCount &- padding)
        }
    }

    /// A priority's 5 bytes: E, the 31-bit dependency, the weight minus 1. A stream can't depend on itself (§5.3.1 of
    /// RFC 7540: a stream error), which is checked after the 5 bytes are read.
    @inlinable
    @_lifetime(reader: copy reader)
    static func priority(_ reader: inout BigEndianBytesReader, of stream: HTTP2StreamID) throws(HTTP2Error) -> HTTP2Priority {
        let word: UInt32, weight: UInt8
        do throws(BytesError) {
            word = try reader.read(UInt32.self)
            weight = try reader.read(UInt8.self)
        } catch {
            throw .connection(.frameSizeError)
        }
        let dependency = word & 0x7FFF_FFFF
        guard dependency != stream.rawValue else { throw .stream(stream, .protocolError) }
        return HTTP2Priority(exclusive: word & 0x8000_0000 != 0, dependency: HTTP2StreamID(uncheckedRawValue: dependency),
                             weight: Int(weight) &+ 1)
    }
}

/// A frame's header, for the frames a connection sees most.
struct HTTP2FrameHeader {
    /// The payload's length, the type, the flags, and the stream but for its last byte.
    private let word: UInt64
    let stream: UInt32

    /// The header at the start of `bytes`: nine of them at least.
    @inline(__always)
    init(_ bytes: RawSpan) {
        word = UInt64(bigEndian: bytes.load(fromByteOffset: 0, as: UInt64.self))
        stream = UInt32(truncatingIfNeeded: word &<< 8) & 0x7FFF_FF00 | UInt32(bytes.byte(at: 8))
    }

    @inline(__always) var length: Int { Int(truncatingIfNeeded: word &>> 40) }
    @inline(__always) var endsStream: Bool { word & 0x0100_0000 != 0 }
    /// DATA, with no flag but END_STREAM.
    @inline(__always) var isPlainData: Bool { word & 0xFF_FE00_0000 == 0 }
    /// HEADERS with END_HEADERS, and no other flag but END_STREAM.
    @inline(__always) var isWholeHeaders: Bool { word & 0xFF_FE00_0000 == 0x01_0400_0000 }
}

/// What ``HTTP2FrameParser/beginData(in:consumed:)`` found.
@frozen
public enum HTTP2DataFrameStart: Sendable, Hashable {
    /// A DATA frame, its payload yet to be read.
    case begun(HTTP2DataFrame)
    /// Another frame, for ``HTTP2FrameParser/next(in:consumed:)``; nothing was consumed.
    case otherFrame
    /// The bytes end before that can be said.
    case needsMore
}

/// A DATA frame's header.
@frozen
public struct HTTP2DataFrame: Sendable, Hashable {
    public let stream: HTTP2StreamID
    /// The payload's bytes without padding.
    public let contentByteCount: Int
    /// The padding after them.
    public let paddingByteCount: Int
    public let endStream: Bool
    /// What counts against flow-control windows: the whole payload.
    public let flowControlledByteCount: Int
}

/// HTTP/2 frames to bytes: each function writes one frame, header and payload, in network byte order.
public enum HTTP2FrameWriter {
    /// A frame header: the payload's length, type, flags, and stream.
    @inlinable
    public static func writeHeader(length: Int, type: HTTP2FrameType, flags: HTTP2FrameFlags, stream: HTTP2StreamID,
                                   to writer: inout BigEndianBytesWriter) throws(BytesError) {
        precondition(length >= 0 && length <= 0xFF_FFFF, "a frame payload's length has 24 bits")
        try writer.write(UInt32(truncatingIfNeeded: length), as: Byte3.self)
        try writer.write(type.rawValue)
        try writer.write(flags.rawValue)
        try writer.write(stream.rawValue)
    }

    /// DATA, unpadded.
    @inlinable
    public static func writeData(_ payload: RawSpan, stream: HTTP2StreamID, endStream: Bool,
                                 to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: payload.byteCount, type: .data, flags: endStream ? .endStream : [], stream: stream, to: &writer)
        try writer.write(payload)
    }

    /// HEADERS carrying a field block fragment, unpadded and without priority.
    @inlinable
    public static func writeHeaders(_ fieldBlock: RawSpan, stream: HTTP2StreamID, endStream: Bool, endHeaders: Bool,
                                    to writer: inout BigEndianBytesWriter) throws(BytesError) {
        var flags: HTTP2FrameFlags = []
        if endStream { flags.insert(.endStream) }
        if endHeaders { flags.insert(.endHeaders) }
        try writeHeader(length: fieldBlock.byteCount, type: .headers, flags: flags, stream: stream, to: &writer)
        try writer.write(fieldBlock)
    }

    /// CONTINUATION.
    @inlinable
    public static func writeContinuation(_ fieldBlock: RawSpan, stream: HTTP2StreamID, endHeaders: Bool,
                                         to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: fieldBlock.byteCount, type: .continuation, flags: endHeaders ? .endHeaders : [], stream: stream, to: &writer)
        try writer.write(fieldBlock)
    }

    /// SETTINGS with the given entries (an empty array for none).
    @inlinable
    public static func writeSettings(_ settings: [(HTTP2SettingID, UInt32)], to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: settings.count &* 6, type: .settings, flags: [], stream: .connection, to: &writer)
        for (id, value) in settings { try writeSetting(id, value, to: &writer) }
    }

    /// One entry of a SETTINGS frame, after a header saying how many there are (6 bytes each): settings without an array.
    @inlinable
    public static func writeSetting(_ id: HTTP2SettingID, _ value: UInt32, to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writer.write(id.rawValue)
        try writer.write(value)
    }

    /// A SETTINGS acknowledgment.
    @inlinable
    public static func writeSettingsAcknowledgment(to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: 0, type: .settings, flags: .ack, stream: .connection, to: &writer)
    }

    /// PING (or its acknowledgment, which echoes the data).
    @inlinable
    public static func writePing(_ opaqueData: UInt64, ack: Bool, to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: 8, type: .ping, flags: ack ? .ack : [], stream: .connection, to: &writer)
        try writer.write(opaqueData)
    }

    /// GOAWAY.
    @inlinable
    public static func writeGoaway(lastStream: HTTP2StreamID, _ code: HTTP2ErrorCode, debugData: RawSpan,
                                   to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: 8 &+ debugData.byteCount, type: .goaway, flags: [], stream: .connection, to: &writer)
        try writer.write(lastStream.rawValue)
        try writer.write(code.rawValue)
        try writer.write(debugData)
    }

    /// RST_STREAM.
    @inlinable
    public static func writeResetStream(_ stream: HTTP2StreamID, _ code: HTTP2ErrorCode, to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: 4, type: .rstStream, flags: [], stream: stream, to: &writer)
        try writer.write(code.rawValue)
    }

    /// WINDOW_UPDATE.
    @inlinable
    public static func writeWindowUpdate(_ increment: UInt32, stream: HTTP2StreamID, to writer: inout BigEndianBytesWriter) throws(BytesError) {
        precondition(increment > 0 && increment <= 0x7FFF_FFFF, "a window increment is 1 through 2³¹ − 1")
        try writeHeader(length: 4, type: .windowUpdate, flags: [], stream: stream, to: &writer)
        try writer.write(increment)
    }

    /// PRIORITY_UPDATE (RFC 9218): a `Priority` field value for a stream.
    @inlinable
    public static func writePriorityUpdate(_ priorityFieldValue: RawSpan, for stream: HTTP2StreamID,
                                           to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writeHeader(length: 4 &+ priorityFieldValue.byteCount, type: .priorityUpdate, flags: [], stream: .connection, to: &writer)
        try writer.write(stream.rawValue)
        try writer.write(priorityFieldValue)
    }
}
