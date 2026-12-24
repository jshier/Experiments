import Bytes
import HTTPBytes

// HTTP2ClientConnection's receiving half (frames and field blocks), and what it queues to send.

extension HTTP2ClientConnection {
    /// What a field block gave.
    enum FieldStep: ~Escapable {
        case field(HTTPFieldView)
        case head(HTTPStatus)
        case headEnd(HTTP2ResponseHead)
        case trailers
        case reset(HTTP2StreamReset)
        /// The block is done with, and no event is due.
        case proceed
    }

    // MARK: - Frames

    /// The next step outside a field block: a frame, or a part of a DATA frame. Goes through frames that say nothing to the
    /// caller until one does.
    mutating func advance(_ bytes: RawSpan, _ consumed: inout Int) throws(HTTP2Error) -> Step {
        while true {
            switch phase {
            case .fields: return .proceed
            case .data:
                let available = bytes.byteCount &- consumed
                if remainingData > 0 {
                    let count = Swift.min(remainingData, available)
                    guard count > 0 else { return .needsMore }
                    let start = consumed
                    consumed &+= count
                    remainingData &-= count
                    if current != 0 { return .data(HTTP2StreamID(uncheckedRawValue: current), start..<consumed) }
                } else if remainingPadding > 0 {
                    let count = Swift.min(remainingPadding, available)
                    guard count > 0 else { return .needsMore }
                    consumed &+= count
                    remainingPadding &-= count
                } else {
                    phase = endsCurrent ? .ending : .frames
                }
            case .ending:
                phase = .frames
                // Cancelled since, if it isn't there.
                guard let slot = slot(of: current) else { continue }
                return receivedEnd(at: slot)
            case .frames:
                if hasRefusedStreams {
                    if let step = nextRefusedStream() { return step }
                    hasRefusedStreams = false
                }
                let rest = bytes.extracting(droppingFirst: consumed)
                if !hasPeerSettings {
                    // The server's preface is its SETTINGS (RFC 9113 §3.4). Asked of the type alone, before the length is
                    // believed: this is where an HTTP/1 server's answer ends up.
                    guard rest.byteCount >= 9 else { return .needsMore }
                    guard rest.byte(at: 3) == HTTP2FrameType.settings.rawValue, rest.byte(at: 4) & HTTP2FrameFlags.ack.rawValue == 0 else {
                        throw .connection(.protocolError)
                    }
                }
                var count = 0
                let step: Step
                switch try parser.beginData(in: rest, consumed: &count) {
                case .needsMore: return .needsMore
                case let .begun(frame):
                    consumed &+= count
                    step = try receiveData(frame)
                case .otherFrame: step = try receiveFrame(rest, &consumed)
                }
                if case .proceed = step { continue }
                return step
            }
        }
    }

    /// A DATA frame's checks and its accounting, all from its header: its payload is counted against the windows as if it
    /// were here, and what it opens again is announced now.
    private mutating func receiveData(_ frame: HTTP2DataFrame) throws(HTTP2Error) -> Step {
        let id = frame.stream.rawValue
        let byteCount = frame.flowControlledByteCount
        guard byteCount <= connectionReceiveWindow else { throw .connection(.flowControlError) }
        connectionReceiveWindow &-= byteCount
        if connectionReceiveWindow <= options.connectionWindowSize &>> 1 {
            try reply(13)
            appendWindowUpdate(options.connectionWindowSize &- connectionReceiveWindow, stream: 0)
            connectionReceiveWindow = options.connectionWindowSize
        }
        phase = .data
        remainingData = frame.contentByteCount
        remainingPadding = frame.paddingByteCount
        endsCurrent = false
        current = 0
        if frame.contentByteCount == 0, !frame.endStream { try countIdleFrame() }

        guard let slot = slot(of: id) else {
            // Given up, and within the window it had: skipped. Any other stream was never opened, or is closed at both ends.
            if let index = try abandonedIndex(of: id) {
                guard byteCount <= abandoned[index].receiveWindow else { throw .connection(.flowControlError) }
                abandoned[index].receiveWindow &-= byteCount
            }
            return .proceed
        }
        guard !streams[slot].hasReceivedEnd else { return try reset(at: slot, .frame, .streamClosed) }
        guard byteCount <= streams[slot].receiveWindow else { return try reset(at: slot, .frame, .flowControlError) }
        streams[slot].receiveWindow &-= byteCount
        guard streams[slot].hasFinalHead else { return try reset(at: slot, .malformedMessage, .protocolError) }
        let remaining = streams[slot].remainingContent
        if remaining >= 0 {
            guard frame.contentByteCount <= remaining else { return try reset(at: slot, .contentLengthMismatch, .protocolError) }
            streams[slot].remainingContent = remaining &- frame.contentByteCount
        }
        if frame.contentByteCount > 0 { idleFrameCount = Swift.max(0, idleFrameCount &- 16 &- frame.contentByteCount &>> 6) }
        current = id
        endsCurrent = frame.endStream
        if !frame.endStream { try openWindow(at: slot) }
        return .proceed
    }

    /// Opens a stream's window again when half of it is used, unless what's left covers the rest of the response (with
    /// room for a frame of padding).
    private mutating func openWindow(at slot: Int) throws(HTTP2Error) {
        let window = streams[slot].receiveWindow, remaining = streams[slot].remainingContent
        guard window <= options.streamWindowSize &>> 1, window < options.streamWindowSize, remaining < 0 || window &- 256 < remaining else { return }
        try reply(13)
        appendWindowUpdate(options.streamWindowSize &- window, stream: streams[slot].id)
        streams[slot].receiveWindow = options.streamWindowSize
    }

    /// Any frame but DATA, once it's all here.
    private mutating func receiveFrame(_ rest: RawSpan, _ consumed: inout Int) throws(HTTP2Error) -> Step {
        var count = 0
        let frame: HTTP2Frame
        do throws(HTTP2Error) {
            frame = try parser.next(in: rest, consumed: &count)
        } catch {
            // A connection error, or a frame that's wrong for its stream alone (a zero increment, a PRIORITY of another
            // size): the stream's end, if it's open; nothing, if it's closed.
            guard case let .stream(stream, code) = error else { throw error }
            consumed &+= count
            try countIdleFrame()
            guard let slot = slot(of: stream.rawValue) else {
                if isIdle(stream.rawValue) { throw .connection(code) }
                return .proceed
            }
            return try reset(at: slot, .frame, code)
        }
        let start = consumed
        consumed &+= count
        switch frame {
        case .needsMore: return .needsMore
        case let .headers(stream, fieldBlock, endStream, endHeaders, _):
            return try beginBlock(stream, fieldBlock, endStream: endStream, endHeaders: endHeaders, rejection: nil)
        case let .rejectedHeaders(stream, fieldBlock, endHeaders, error):
            return try beginBlock(stream, fieldBlock, endStream: false, endHeaders: endHeaders, rejection: error.code)
        case let .continuation(_, fieldBlock, endHeaders):
            try block.append(fieldBlock)
            if endHeaders { phase = .fields }
            return .proceed
        case let .resetStream(stream, code):
            guard let slot = slot(of: stream.rawValue) else {
                // For a stream given up or closed: it crossed this end's last frame (§5.1).
                guard !isIdle(stream.rawValue) else { throw .connection(.protocolError) }
                try countIdleFrame()
                return .proceed
            }
            remove(at: slot)
            return .reset(stream, HTTP2StreamReset(cause: .peer, code: code))
        case let .settings(settings):
            try countIdleFrame()
            try receive(settings)
            return .proceed
        case let .ping(ack, opaqueData):
            try countIdleFrame()
            if !ack {
                try reply(17)
                append(17) { writer throws(BytesError) in try HTTP2FrameWriter.writePing(opaqueData, ack: true, to: &writer) }
            }
            return .proceed
        case let .windowUpdate(stream, increment):
            try countIdleFrame()
            return try openSendWindow(of: stream.rawValue, by: Int(increment))
        case let .goaway(last, code, debugData):
            try countIdleFrame()
            // Streams of ours are odd, and the last only ever goes down (§6.8).
            guard last.rawValue == 0 || last.isClientInitiated, last.rawValue <= lastProcessedStream ?? .max else {
                throw .connection(.protocolError)
            }
            lastProcessedStream = last.rawValue
            hasRefusedStreams = true
            let end = start &+ count
            return .goingAway(last, code, end &- debugData.byteCount..<end)
        case .priority, .unknown:
            try countIdleFrame()
            return .proceed
        // Push was disabled from the start (§8.4). A server doesn't send PRIORITY_UPDATE (RFC 9218 §7.1).
        case .pushPromise, .priorityUpdate: throw .connection(.protocolError)
        // Taken by `beginData`.
        case .data: throw .connection(.internalError)
        }
    }

    private mutating func receive(_ settings: borrowing HTTP2SettingsPayload) throws(HTTP2Error) {
        if settings.isAcknowledgment {
            // Of the one SETTINGS sent. A second is no more allowed than a CONTINUATION of nothing.
            guard awaitsAcknowledgment else { throw .connection(.protocolError) }
            awaitsAcknowledgment = false
            return
        }
        let old = peerSettings
        for index in 0..<settings.count {
            let (id, value) = settings.setting(at: index)
            // A server can't enable push, nor take extended CONNECT back (RFC 9113 §6.5.2, RFC 8441 §3).
            if id == .enablePush, value != 0 { throw .connection(.protocolError) }
            if id == .enableConnectProtocol, value == 0, peerSettings.enableConnectProtocol { throw .connection(.protocolError) }
            try peerSettings.apply(id, value)
            // Each one: the next field block has to announce the smallest (RFC 7541 §4.2).
            if id == .headerTableSize { encoder.setPeerMaximumTableSize(Int(value)) }
        }
        hasPeerSettings = true
        // Open streams' windows move with the initial one, below zero if need be (§6.9.2).
        let change = Int(peerSettings.initialWindowSize) &- Int(old.initialWindowSize)
        if change != 0 {
            for slot in streams.indices {
                streams[slot].sendWindow &+= change
                guard streams[slot].sendWindow <= Self.maximumWindow else { throw .connection(.flowControlError) }
            }
        }
        try reply(9)
        append(9) { writer throws(BytesError) in try HTTP2FrameWriter.writeSettingsAcknowledgment(to: &writer) }
    }

    private mutating func openSendWindow(of id: UInt32, by increment: Int) throws(HTTP2Error) -> Step {
        guard id != 0 else {
            connectionSendWindow &+= increment
            guard connectionSendWindow <= Self.maximumWindow else { throw .connection(.flowControlError) }
            return .proceed
        }
        guard let slot = slot(of: id) else {
            guard !isIdle(id) else { throw .connection(.protocolError) }
            return .proceed
        }
        streams[slot].sendWindow &+= increment
        guard streams[slot].sendWindow <= Self.maximumWindow else { return try reset(at: slot, .frame, .flowControlError) }
        return .proceed
    }

    /// The first open stream past GOAWAY's last, given up: in their own order, so that those asked again elsewhere keep theirs.
    private mutating func nextRefusedStream() -> Step? {
        guard let last = lastProcessedStream else { return nil }
        var slot = -1
        for index in streams.indices where streams[index].id > last && (slot < 0 || streams[index].id < streams[slot].id) { slot = index }
        guard slot >= 0 else { return nil }
        let stream = HTTP2StreamID(uncheckedRawValue: streams[slot].id)
        abandon(at: slot)
        return .reset(stream, HTTP2StreamReset(cause: .goingAway, code: .refusedStream))
    }

    /// The response's end, from END_STREAM.
    private mutating func receivedEnd(at slot: Int) -> Step {
        let stream = HTTP2StreamID(uncheckedRawValue: streams[slot].id)
        guard streams[slot].remainingContent <= 0 else {
            abandon(at: slot)
            appendResetStream(stream, .protocolError)
            return .reset(stream, HTTP2StreamReset(cause: .contentLengthMismatch, code: .protocolError))
        }
        streams[slot].hasReceivedEnd = true
        if streams[slot].hasSentEnd { remove(at: slot) }
        return .end(stream)
    }

    // MARK: - Field blocks

    /// A HEADERS frame. Its block is decoded even when its stream can't take it: HPACK's table follows every block (§4.3).
    private mutating func beginBlock(_ stream: HTTP2StreamID, _ fieldBlock: RawSpan, endStream: Bool, endHeaders: Bool,
                                     rejection: HTTP2ErrorCode?) throws(HTTP2Error) -> Step {
        try block.append(fieldBlock)
        if endHeaders { phase = .fields }
        current = 0
        guard let slot = slot(of: stream.rawValue) else {
            _ = try abandonedIndex(of: stream.rawValue)
            return .proceed
        }
        if let rejection { return try reset(at: slot, .frame, rejection) }
        guard !streams[slot].hasReceivedEnd else { return try reset(at: slot, .frame, .streamClosed) }
        let isTrailers = streams[slot].hasFinalHead
        guard endStream || !isTrailers else { return try reset(at: slot, .malformedMessage, .protocolError) }
        current = stream.rawValue
        endsCurrent = endStream
        section = HTTPResponseSection(isTrailers: isTrailers)
        return .proceed
    }

    /// The next step of a whole block. Connection errors fail the connection here.
    @_lifetime(&self)
    mutating func fieldStep() throws(HTTP2Error) -> FieldStep {
        // The stream was given up (or never took the block).
        guard current != 0, slot(of: current) != nil else { return try skipBlock(nil) }
        let isTrailers = section.isTrailers
        if isTrailers, !section.hasBegun {
            section.hasBegun = true
            return .trailers
        }
        // One field at a time, returned as decoded, or a verdict that ends the block.
        let cause: HTTP2StreamReset.Cause?
        do throws(HPACKError) {
            if let field = try decoder.next(in: block.block) {
                switch section.judge(name: field.name, value: field.value, knownName: field.knownName, charactersChecked: field.hasValidCharacters) {
                case .field: return .field(field.view)
                case let .status(status): return .head(status)
                case let .malformedFields(error): cause = .malformedFields(error)
                case .malformedMessage: cause = .malformedMessage
                }
            } else {
                cause = nil
            }
        } catch {
            guard error == .headerListTooLarge else { throw fail(error.http2Error(stream: .connection).code) }
            cause = .headerListTooLarge
        }
        if let cause { return try skipBlock(cause) }
        return try endBlock(isTrailers: isTrailers)
    }

    /// Decodes the rest of the block for its effect on the table, and resets the stream if there's a cause.
    @_lifetime(&self)
    private mutating func skipBlock(_ cause: HTTP2StreamReset.Cause?) throws(HTTP2Error) -> FieldStep {
        do throws(HPACKError) { try decoder.skipRest(of: block.block) } catch { throw fail(error.http2Error(stream: .connection).code) }
        block.removeAll()
        phase = .frames
        guard let cause, let slot = slot(of: current) else { return .proceed }
        return try endWithReset(at: slot, cause)
    }

    @_lifetime(&self)
    private mutating func endWithReset(at slot: Int, _ cause: HTTP2StreamReset.Cause) throws(HTTP2Error) -> FieldStep {
        let code: HTTP2ErrorCode = switch cause {
        case .headerListTooLarge: .cancel
        case .tooManyInterimResponses: .enhanceYourCalm
        default: .protocolError
        }
        do throws(HTTP2Error) { _ = try reset(at: slot, cause, code) } catch { throw fail(error.code) }
        return .reset(HTTP2StreamReset(cause: cause, code: code))
    }

    /// The block's end: the head's, or the response's after trailers.
    @_lifetime(&self)
    private mutating func endBlock(isTrailers: Bool) throws(HTTP2Error) -> FieldStep {
        block.removeAll()
        phase = endsCurrent ? .ending : .frames
        // There: `fieldStep` looked.
        guard let slot = slot(of: current), !isTrailers else { return .proceed }
        guard section.hasBegun else { return try endWithReset(at: slot, .malformedFields(.missingPseudoHeader)) }
        let status = section.status
        if status.code < 200 {
            guard !endsCurrent else { return try endWithReset(at: slot, .malformedMessage) }
            streams[slot].interimCount &+= 1
            guard streams[slot].interimCount <= options.maximumInterimResponseCount else {
                return try endWithReset(at: slot, .tooManyInterimResponses)
            }
            return .headEnd(HTTP2ResponseHead(status: status, contentLength: nil, endsStream: false))
        }
        idleFrameCount = 0
        let length = section.bodyLength(isHead: streams[slot].isHead, isConnect: streams[slot].isConnect)
        streams[slot].hasFinalHead = true
        streams[slot].remainingContent = length ?? -1
        return .headEnd(HTTP2ResponseHead(status: status, contentLength: length, endsStream: endsCurrent))
    }

    // MARK: - Streams

    func isIdle(_ id: UInt32) -> Bool { id & 1 == 0 || id >= nextStreamID }

    mutating func slot(of id: UInt32) -> Int? {
        if lastSlot < streams.count, streams[lastSlot].id == id { return lastSlot }
        for slot in streams.indices where streams[slot].id == id {
            lastSlot = slot
            return slot
        }
        return nil
    }

    /// Forgets a stream closed at both ends, or by the server.
    mutating func remove(at slot: Int) {
        streams.swapAt(slot, streams.count &- 1)
        streams.removeLast()
    }

    /// Forgets a stream the server may still be sending on.
    mutating func abandon(at slot: Int) {
        let index = abandonedCount & 15
        forgottenStream = Swift.max(forgottenStream, abandoned[index].id)
        abandoned[index] = AbandonedStream(id: streams[slot].id, receiveWindow: streams[slot].receiveWindow)
        abandonedCount &+= 1
        if current == streams[slot].id {
            current = 0
            endsCurrent = false
        }
        remove(at: slot)
    }

    /// Where a stream that isn't open, but got a frame only an open one should, is remembered as given up; `nil` for one
    /// too old to be sure about.
    ///
    /// - Throws: PROTOCOL_ERROR for a stream never opened, STREAM_CLOSED for one closed at both ends (§5.1).
    private func abandonedIndex(of id: UInt32) throws(HTTP2Error) -> Int? {
        guard !isIdle(id) else { throw .connection(.protocolError) }
        for index in abandoned.indices where abandoned[index].id == id { return index }
        guard id <= forgottenStream else { throw .connection(.streamClosed) }
        return nil
    }

    /// Resets a stream for something the server did.
    private mutating func reset(at slot: Int, _ cause: HTTP2StreamReset.Cause, _ code: HTTP2ErrorCode) throws(HTTP2Error) -> Step {
        let stream = HTTP2StreamID(uncheckedRawValue: streams[slot].id)
        abandon(at: slot)
        try reply(13)
        appendResetStream(stream, code)
        return .reset(stream, HTTP2StreamReset(cause: cause, code: code))
    }

    /// The request's end was framed.
    mutating func sentEnd(at slot: Int) {
        streams[slot].hasSentEnd = true
        if streams[slot].hasReceivedEnd { remove(at: slot) }
    }

    /// Counts a frame that carried nothing.
    private mutating func countIdleFrame() throws(HTTP2Error) {
        idleFrameCount &+= 1
        guard idleFrameCount <= options.maximumIdleFrameCount else { throw .connection(.enhanceYourCalm) }
    }

    /// Ends the connection with GOAWAY; the error to throw for it.
    mutating func fail(_ code: HTTP2ErrorCode) -> HTTP2Error {
        let error = HTTP2Error.connection(code)
        failure = error
        appendGoaway(code)
        return error
    }

    // MARK: - Output

    /// Counts bytes about to be queued in answer to the server.
    private mutating func reply(_ byteCount: Int) throws(HTTP2Error) {
        replyByteCount &+= byteCount
        guard replyByteCount <= options.maximumPendingReplyByteCount else { throw .connection(.enhanceYourCalm) }
    }

    /// Queues exactly `byteCount` bytes, written by `body`.
    mutating func append(_ byteCount: Int, _ body: (inout BigEndianBytesWriter) throws(BytesError) -> Void) {
        output.makeRoom(for: byteCount)
        output.withFreeCapacity(byteCount: byteCount) { span, written in
            Self.write(to: &span, body)
            written = byteCount
        }
    }

    /// Writes frames into room made for them.
    static func write(to span: inout MutableRawSpan, _ body: (inout BigEndianBytesWriter) throws(BytesError) -> Void) {
        do throws(BytesError) {
            var writer = try BigEndianBytesWriter(&span, atByteOffset: 0)
            try body(&writer)
        } catch {
            preconditionFailure("a frame longer than the room made for it")
        }
    }

    mutating func appendSettings() {
        let options = options
        let entries = 3 + (options.headerTableSize == 4_096 ? 0 : 1) + (options.maximumFrameSize == 16_384 ? 0 : 1)
        append(9 + 6 * entries) { writer throws(BytesError) in
            try HTTP2FrameWriter.writeHeader(length: 6 * entries, type: .settings, flags: [], stream: .connection, to: &writer)
            try HTTP2FrameWriter.writeSetting(.enablePush, 0, to: &writer)
            try HTTP2FrameWriter.writeSetting(.initialWindowSize, UInt32(options.streamWindowSize), to: &writer)
            try HTTP2FrameWriter.writeSetting(.maxHeaderListSize, UInt32(options.maximumHeaderListSize), to: &writer)
            if options.headerTableSize != 4_096 {
                try HTTP2FrameWriter.writeSetting(.headerTableSize, UInt32(options.headerTableSize), to: &writer)
            }
            if options.maximumFrameSize != 16_384 {
                try HTTP2FrameWriter.writeSetting(.maxFrameSize, UInt32(options.maximumFrameSize), to: &writer)
            }
        }
    }

    mutating func appendWindowUpdate(_ increment: Int, stream: UInt32) {
        append(13) { writer throws(BytesError) in
            try HTTP2FrameWriter.writeWindowUpdate(UInt32(increment), stream: HTTP2StreamID(uncheckedRawValue: stream), to: &writer)
        }
    }

    mutating func appendResetStream(_ stream: HTTP2StreamID, _ code: HTTP2ErrorCode) {
        append(13) { writer throws(BytesError) in try HTTP2FrameWriter.writeResetStream(stream, code, to: &writer) }
    }

    /// GOAWAY: no stream of the server's was processed, since none could be opened.
    mutating func appendGoaway(_ code: HTTP2ErrorCode) {
        append(17) { writer throws(BytesError) in
            try HTTP2FrameWriter.writeGoaway(lastStream: .connection, code, debugData: RawSpan(), to: &writer)
        }
    }

    /// Encodes a field block of up to `bound` bytes into HEADERS, and CONTINUATION frames if it's longer than the server
    /// takes in one, where `output` has room for them.
    static func appendHeaders(to output: inout ByteBuffer, encoder: inout HPACKEncoder, bound: Int, limit: Int, stream: UInt32, endStream: Bool,
                              _ encode: (inout HPACKEncoder, inout OutputRawSpan) throws(HPACKError) -> Void) {
        output.withFreeCapacity(byteCount: 9 + bound + 9 * (bound / limit)) { span, written in
            let byteCount = span.withOutputRawSpan(overwritingFrom: 9) { output in
                do throws(HPACKError) { try encode(&encoder, &output) } catch { preconditionFailure("a field block longer than its bound") }
                return output.byteCount
            }
            let continuations = byteCount == 0 ? 0 : (byteCount - 1) / limit
            // From the last: each fragment moves up by the frame headers before it.
            var index = continuations
            while index > 0 {
                let start = 9 + index * limit
                let count = Swift.min(limit, byteCount - index * limit)
                span.copyBytes(within: start..<start + count, toByteOffset: start + 9 * index)
                var header = span._mutatingExtracting(start + 9 * index - 9..<start + 9 * index)
                write(to: &header) { writer throws(BytesError) in
                    try HTTP2FrameWriter.writeHeader(length: count, type: .continuation, flags: index == continuations ? .endHeaders : [],
                                                     stream: HTTP2StreamID(uncheckedRawValue: stream), to: &writer)
                }
                index -= 1
            }
            var flags: HTTP2FrameFlags = continuations == 0 ? .endHeaders : []
            if endStream { flags.insert(.endStream) }
            write(to: &span) { writer throws(BytesError) in
                try HTTP2FrameWriter.writeHeader(length: Swift.min(limit, byteCount), type: .headers, flags: flags,
                                                 stream: HTTP2StreamID(uncheckedRawValue: stream), to: &writer)
            }
            written = 9 + byteCount + 9 * continuations
        }
    }
}
