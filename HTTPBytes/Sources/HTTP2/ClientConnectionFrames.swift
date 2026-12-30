import Bytes
import HTTPBytes

// HTTP2ClientConnection's receiving half (frames and field blocks), and what it queues to send.

extension HTTP2ClientConnection {
    /// What a field block gave.
    enum FieldStep: ~Escapable {
        case field(HTTPFieldView)
        case head(HTTPStatus)
        case headEnd(HTTP2ResponseHead)
        case reset(HTTP2StreamReset)
        /// The block is done with, and no event is due.
        case proceed
    }

    // MARK: - Frames

    /// What most calls for a body come to: more of a DATA frame, or a new one, unpadded, of the stream asked for last or the one after it, that changes
    /// nothing but counts.
    /// All of its content that's here; `nil` for whatever isn't that, which is ``advance(_:_:)``'s.
    ///
    /// (Its rules are `receiveData`'s; a frame that breaks one, or uses half a window, goes there.)
    @inline(__always)
    mutating func takeData(_ bytes: RawSpan, _ consumed: inout Int) -> Range<Int>? {
        guard phase == .frames, bytes.byteCount > 9 else {
            guard phase == .data, current != 0, remainingData > 0, bytes.byteCount > 0 else { return nil }
            let count = Swift.min(remainingData, bytes.byteCount)
            remainingData &-= count
            if remainingData == 0, remainingPadding == 0 { phase = endsCurrent ? .ending : .frames }
            consumed = count
            return 0..<count
        }
        let header = HTTP2FrameHeader(bytes), length = header.length
        var slot = lastSlot
        guard header.isPlainData, length > 0, length <= parser.maximumFrameSize, parser.continuing == 0, hasPeerSettings, !hasRefusedStreams,
              slot < streams.count else { return nil }
        if streams[slot].id != header.stream {
            // Their turn, probably. (Or it's searched for, but not here.)
            slot = slot &+ 1 < streams.count ? slot &+ 1 : 0
            guard streams[slot].id == header.stream else { return nil }
            lastSlot = slot
        }
        guard streams[slot].hasFinalHead, !streams[slot].hasReceivedEnd else { return nil }
        let window = streams[slot].receiveWindow &- length, connectionWindow = connectionReceiveWindow &- length
        let remaining = streams[slot].remainingContent
        guard window > streams[slot].lowWindow, connectionWindow > options.connectionWindowSize &>> 1, remaining < 0 || length <= remaining else {
            return nil
        }
        streams[slot].receiveWindow = window
        connectionReceiveWindow = connectionWindow
        if remaining >= 0 { streams[slot].remainingContent = remaining &- length }
        if idleFrames.count > 0 { idleFrames.count = Swift.max(0, idleFrames.count &- 16 &- length &>> 6) }
        current = header.stream
        endsCurrent = header.endsStream
        let count = Swift.min(length, bytes.byteCount &- 9)
        remainingData = length &- count
        remainingPadding = 0
        phase = remainingData > 0 ? .data : endsCurrent ? .ending : .frames
        consumed = 9 &+ count
        return 9..<consumed
    }

    /// The next step outside a field block: a frame, or a part of a DATA frame. Goes through frames that say nothing to the
    /// caller until one does.
    mutating func advance(_ bytes: RawSpan, _ consumed: inout Int) throws(HTTP2Error) -> Step {
        while true {
            switch phase {
            case .fields: return .proceed
            // (Not reached: whoever asks sees `failure` first.)
            case .failed: return .needsMore
            case .block:
                guard current != 0 else {
                    try skipBlock()
                    continue
                }
                phase = .fields
                guard section.isTrailers else { return .proceed }
                section.hasBegun = true
                return .trailers(HTTP2StreamID(uncheckedRawValue: current))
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
                guard rest.byteCount >= 9 else { return .needsMore }
                if !hasPeerSettings {
                    // The server's preface is its SETTINGS (RFC 9113 §3.4). Asked of the type alone, before the length is
                    // believed: this is where an HTTP/1 server's answer ends up.
                    guard rest.byte(at: 3) == HTTP2FrameType.settings.rawValue, rest.byte(at: 4) & HTTP2FrameFlags.ack.rawValue == 0 else {
                        throw .connection(.protocolError)
                    }
                }
                var count = 0
                let step: Step
                // A response's usual HEADERS: whole, in one frame.
                if rest.byteCount > 9, case let header = HTTP2FrameHeader(rest), header.isWholeHeaders, header.length <= rest.byteCount &- 9,
                   header.length <= parser.maximumFrameSize, header.stream != 0, parser.continuing == 0 {
                    let end = 9 &+ header.length
                    consumed &+= end
                    step = try beginBlock(HTTP2StreamID(uncheckedRawValue: header.stream), rest.extracting(9..<end), endStream: header.endsStream,
                                          endHeaders: true, rejection: nil)
                    if case .proceed = step { continue }
                    return step
                }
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
        if frame.contentByteCount > 0 { idleFrames.count = Swift.max(0, idleFrames.count &- 16 &- frame.contentByteCount &>> 6) }
        current = id
        endsCurrent = frame.endStream
        if !frame.endStream { try openWindow(at: slot) }
        // (Padding is nobody's to consume.)
        if streams[slot].holdsWindow, byteCount > frame.contentByteCount { didConsume(byteCount &- frame.contentByteCount, on: frame.stream) }
        return .proceed
    }

    /// Opens a stream's window again when half of it is used, unless what's left covers the rest of the response (with
    /// room for a frame of padding).
    private mutating func openWindow(at slot: Int) throws(HTTP2Error) {
        let window = streams[slot].receiveWindow, remaining = streams[slot].remainingContent
        guard !streams[slot].holdsWindow, window <= options.streamWindowSize &>> 1, window < options.streamWindowSize, remaining < 0 || window &- 256 < remaining else { return }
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
            if endHeaders { phase = .block }
            return .proceed
        case let .resetStream(stream, code):
            guard let slot = slot(of: stream.rawValue) else {
                // For a stream given up or closed: it crossed this end's last frame (§5.1).
                guard !isIdle(stream.rawValue) else { throw .connection(.protocolError) }
                try countIdleFrame()
                return .proceed
            }
            remove(at: slot)
            if spliceCount > 0 { dropFrames(of: stream.rawValue) }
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
            } else if opaqueData == Self.measuringPing { didAnswer(bySettings: false) }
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
            // Of SETTINGS sent. One more is no more allowed than a CONTINUATION of nothing.
            guard unacknowledgedSettings > 0 else { throw .connection(.protocolError) }
            unacknowledgedSettings &-= 1
            didAnswer(bySettings: true)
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
        if !decoder.hasScratch { decoder.makeScratch() }
        if endHeaders { phase = .block }
        current = 0
        guard let slot = slot(of: stream.rawValue) else {
            _ = try abandonedIndex(of: stream.rawValue)
            return .proceed
        }
        if let rejection { return try reset(at: slot, .frame, rejection) }
        guard !streams[slot].hasReceivedEnd else { return try reset(at: slot, .frame, .streamClosed) }
        let isTrailers = streams[slot].hasFinalHead
        // A tunnel has none: only DATA, and what manages a stream (§8.5).
        guard !isTrailers || endStream && !streams[slot].isConnect else { return try reset(at: slot, .malformedMessage, .protocolError) }
        current = stream.rawValue
        endsCurrent = endStream
        section = HTTPResponseSection(isTrailers: isTrailers)
        return .proceed
    }

    /// What the decoder's step gave, where it's more than a field to hand on: a field to judge, the block's end, or an error. Connection
    /// errors fail the connection here.
    @_lifetime(&self)
    mutating func fieldStep(_ raw: DecodedField) throws(HTTP2Error) -> FieldStep {
        guard raw.status != DecodedField.end else { return try endBlock(isTrailers: section.isTrailers) }
        let cause: HTTP2StreamReset.Cause
        if raw.status < DecodedField.end {
            let field = HTTPDecodedField(raw, block: block.block, decoder: &decoder)
            switch section.judge(name: field.name, value: field.value, knownName: field.knownName, charactersChecked: field.hasValidCharacters) {
            case .field: return .field(field.view)
            case let .status(status): return .head(status)
            case let .malformedFields(error): cause = .malformedFields(error)
            case .malformedMessage: cause = .malformedMessage
            }
        } else {
            let error = HPACKError(code: raw.status)
            guard error == .headerListTooLarge else { throw fail(error.http2Error(stream: .connection).code) }
            cause = .headerListTooLarge
        }
        do throws(HTTP2Error) { try skipBlock() } catch { throw fail(error.code) }
        // There: `Phase.fields` says so.
        guard let slot = slot(of: current) else { return .proceed }
        return try endWithReset(at: slot, cause)
    }

    /// Decodes the rest of the block for its effect on the table.
    private mutating func skipBlock() throws(HTTP2Error) {
        do throws(HPACKError) { try decoder.skipRest(of: block.block) } catch { throw error.http2Error(stream: .connection) }
        block.removeAll()
        phase = .frames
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
        idleFrames.count = 0
        let length = section.bodyLength(isHead: streams[slot].isHead, isConnect: streams[slot].isConnect)
        streams[slot].hasFinalHead = true
        if streams[slot].isConnect { streams[slot].isConnect = status.code < 300 }
        streams[slot].remainingContent = length ?? -1
        return .headEnd(HTTP2ResponseHead(status: status, contentLength: length, endsStream: endsCurrent))
    }

    // MARK: - Streams

    func isIdle(_ id: UInt32) -> Bool { id & 1 == 0 || id >= nextStreamID }

    mutating func slot(of id: UInt32) -> Int? {
        if lastSlot < streams.count, streams[lastSlot].id == id { return lastSlot }
        guard let slot = nextSlot(of: id) else { return nil }
        lastSlot = slot
        return slot
    }

    /// Where a stream is, searched from the place after the last one asked for: servers that send several responses at once take turns.
    private func nextSlot(of id: UInt32) -> Int? {
        let all = streams.span, next = Swift.min(lastSlot &+ 1, all.count)
        // Unsafe: places that aren't checked. Safe: `lastSlot` was one, never negative, so `next` is from 0 through the count.
        for slot in next..<all.count where unsafe all[unchecked: slot].id == id { return slot }
        for slot in 0..<next where unsafe all[unchecked: slot].id == id { return slot }
        return nil
    }

    /// Forgets a stream closed at both ends, or by the server.
    mutating func remove(at slot: Int) {
        if options.windowsFollowPath { return removeWithWindow(at: slot) }
        streams.swapAt(slot, streams.count &- 1)
        streams.removeLast()
    }

    /// (All of it out of line: a call before the rest had every other connection's streams pay for its frame.)
    @inline(never)
    private mutating func removeWithWindow(at slot: Int) {
        receiveWindow.didEnd(UInt64(streams[slot].id))
        streams.swapAt(slot, streams.count &- 1)
        streams.removeLast()
    }

    /// Forgets a stream the server may still be sending on.
    mutating func abandon(at slot: Int) {
        let index = abandonedCount & 15
        forgottenStream = Swift.max(forgottenStream, abandoned[index].id)
        abandoned[index] = AbandonedStream(id: streams[slot].id, receiveWindow: streams[slot].receiveWindow)
        abandonedCount &+= 1
        if spliceCount > 0 { dropFrames(of: streams[slot].id) }
        if current == streams[slot].id {
            current = 0
            endsCurrent = false
            if phase == .fields { phase = .block }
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
        guard idleFrames.count(upTo: options.maximumIdleFrameCount) else { throw .connection(.enhanceYourCalm) }
    }

    /// Ends the connection with GOAWAY; the error to throw for it.
    mutating func fail(_ code: HTTP2ErrorCode) -> HTTP2Error {
        let error = HTTP2Error.connection(code)
        failure = error
        phase = .failed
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
        makeRoom(for: byteCount)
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
