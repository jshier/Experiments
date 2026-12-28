import Bytes
import HTTPBytes

// HTTP3ClientConnection's receiving half (request streams, the server's own streams, and field sections), and what it queues to
// write.

/// The integers before a payload (a frame's type and length, or a stream's type), which may be cut anywhere.
struct HTTP3PartialHeader {
    /// What came of them so far, when they were cut.
    private var bytes = InlineArray<16, UInt8>(repeating: 0)
    private(set) var count = 0

    /// Takes `integers` (1 or 2) variable-length integers from `input` past `consumed`, or, if they don't end there, all of it.
    mutating func take(_ integers: Int, from input: RawSpan, _ consumed: inout Int) -> (UInt64, UInt64)? {
        guard consumed < input.byteCount else { return nil }
        if count == 0 {
            let rest = input.extracting(droppingFirst: consumed)
            // A type of one byte, as every frame's here is, and what's needed to read the length at once.
            if integers == 2, rest.byteCount >= 9, rest.byte(at: 0) < 0x40 {
                let (length, end) = Self.length(rest)
                consumed &+= end
                return (UInt64(rest.byte(at: 0)), length)
            }
            if let (first, second, byteCount) = Self.read(integers, rest) {
                consumed &+= byteCount
                return (first, second)
            }
        }
        // At most 16 bytes, a few at a time: rare.
        while consumed < input.byteCount {
            bytes[count] = input.byte(at: consumed)
            count &+= 1
            consumed &+= 1
            if let (first, second, _) = Self.read(integers, bytes.span.bytes.extracting(first: count)) {
                count = 0
                return (first, second)
            }
        }
        return nil
    }

    /// The length after a type of one byte, and where it ends, in at least nine bytes: 1, 2, 4, or 8 of them, as its first two bits say
    /// (RFC 9000 §16).
    @inline(__always)
    static func length(_ input: RawSpan) -> (UInt64, end: Int) {
        let word = UInt64(bigEndian: input.load(fromByteOffset: 1, as: UInt64.self))
        // By branches, which are predicted, not a shift by the size: the next frame's place waits for the length.
        if word &>> 62 == 2 { return (word &>> 32 & 0x3FFF_FFFF, 5) }
        if word &>> 62 == 1 { return (word &>> 48 & 0x3FFF, 3) }
        if word &>> 62 == 0 { return (word &>> 56, 2) }
        return (word & 0x3FFF_FFFF_FFFF_FFFF, 9)
    }

    private static func read(_ integers: Int, _ input: RawSpan) -> (UInt64, UInt64, Int)? {
        var reader = BigEndianBytesReader(input)
        // `try?`: a QUIC integer is never invalid, so running out is the only error.
        guard let first = try? reader.read(.quic) else { return nil }
        guard integers == 2 else { return (first, 0, reader.byteOffset) }
        guard let second = try? reader.read(.quic) else { return nil }
        return (first, second, reader.byteOffset)
    }
}

extension HTTP3ClientConnection {
    /// What a field section gave.
    enum FieldStep: ~Escapable {
        case field(HTTPFieldView)
        case head(HTTPStatus)
        case headEnd(HTTP3ResponseHead)
        case reset(HTTP3StreamReset)
        /// The section is done with, and no event is due.
        case proceed
    }

    /// What most calls for a body come to: more of a DATA frame, or a new one, of the request asked for last or the one after it, that changes nothing but counts.
    /// All of its content that's here, up to `consumed`: where that begins (one word, which costs a frame less than a range), or -1 for whatever isn't that, which is
    /// ``advance(_:isFinished:_:_:)``'s.
    ///
    /// (Its rules are `beginFrame`'s; a frame that breaks one goes there.)
    @usableFromInline
    mutating func takeData(_ bytes: RawSpan, _ id: UInt64, _ consumed: inout Int) -> Int {
        var slot = lastSlot
        guard !isDecoding, !hasRefusedStreams, bytes.byteCount > 0, slot < streams.count, failure == nil else { return -1 }
        if streams[slot].id != id {
            // Their turn, probably. (Or it's searched for, but not here: a call would cost every frame its registers saved.)
            slot = slot &+ 1 < streams.count ? slot &+ 1 : 0
            guard streams[slot].id == id else { return -1 }
            lastSlot = slot
        }
        if streams[slot].phase == .data {
            let remaining = streams[slot].remaining, count = Swift.min(remaining, bytes.byteCount)
            guard count > 0 else { return -1 }
            streams[slot].remaining = remaining &- count
            if count == remaining { streams[slot].phase = .header }
            consumed = count
            return 0
        }
        guard streams[slot].phase == .header, bytes.byteCount >= 9, bytes.byte(at: 0) == 0, streams[slot].header.count == 0, streams[slot].hasFinalHead,
              !streams[slot].hasReceivedEnd, streams[slot].parser.isInBody else { return -1 }
        let (length, start) = HTTP3PartialHeader.length(bytes), byteCount = Int(truncatingIfNeeded: length)
        let remaining = streams[slot].remainingContent
        guard byteCount > 0, remaining < 0 || byteCount <= remaining, bytes.byteCount > start else { return -1 }
        if remaining >= 0 { streams[slot].remainingContent = remaining &- byteCount }
        if idleFrames.count > 0 { idleFrames.count = Swift.max(0, idleFrames.count &- 16 &- byteCount &>> 6) }
        let count = Swift.min(byteCount, bytes.byteCount &- start)
        streams[slot].remaining = byteCount &- count
        streams[slot].phase = count == byteCount ? .header : .data
        consumed = start &+ count
        return start
    }

    /// The next step outside a field section.
    mutating func advance(_ bytes: RawSpan, isFinished: Bool, _ id: UInt64, _ consumed: inout Int) throws(HTTP3Error) -> Step {
        if hasRefusedStreams {
            if let step = nextRefusedStream() { return step }
            hasRefusedStreams = false
        }
        if let slot = slot(of: id) { return try advanceRequest(at: slot, bytes, isFinished: isFinished, &consumed) }
        switch id & 3 {
        case 3: return try advancePeerStream(id, bytes, isFinished: isFinished, &consumed)
        // No extension here lets the server open one (RFC 9114 §6.1).
        case 1:
            guard options.acceptsWebTransportStreams else { throw .connection(.streamCreationError) }
            return try advancePeerStream(id, bytes, isFinished: isFinished, &consumed)
        // A request that's over.
        default:
            consumed = bytes.byteCount
            return .needsMore
        }
    }

    // MARK: - Request streams

    private mutating func advanceRequest(at slot: Int, _ bytes: RawSpan, isFinished: Bool, _ consumed: inout Int) throws(HTTP3Error) -> Step {
        if streams[slot].hasReceivedEnd {
            consumed = bytes.byteCount
            return .needsMore
        }
        while true {
            let phase = streams[slot].phase
            if phase == .blocked { return .needsMore }
            if phase == .header {
                guard let (type, length) = streams[slot].header.take(2, from: bytes, &consumed) else {
                    guard isFinished else { return .needsMore }
                    // Cut short (§7.1).
                    guard streams[slot].header.count == 0 else { throw .connection(.frameError) }
                    return receivedEnd(at: slot)
                }
                if let reset = try beginFrame(HTTP3FrameType(rawValue: type), length: Int(truncatingIfNeeded: length), at: slot) { return reset }
                continue
            }
            let remaining = streams[slot].remaining
            let count = Swift.min(remaining, bytes.byteCount &- consumed)
            let range = consumed..<consumed &+ count
            consumed &+= count
            streams[slot].remaining = remaining &- count
            if phase == .fields {
                streams[slot].section.makeRoom(for: count)
                streams[slot].section.append(copying: bytes.extracting(range))
            }
            if phase == .data, count > 0 {
                if count == remaining { streams[slot].phase = .header }
                return .data(range)
            }
            guard count == remaining else {
                guard !isFinished else { throw .connection(.frameError) }
                return .needsMore
            }
            if phase == .fields { return try beginSection(at: slot) }
            streams[slot].phase = .header
        }
    }

    /// A frame's checks, all from its type and length.
    ///
    /// - Returns: The stream's reset, if it can't take the frame.
    private mutating func beginFrame(_ type: HTTP3FrameType, length: Int, at slot: Int) throws(HTTP3Error) -> Step? {
        try streams[slot].parser.begin(type)
        streams[slot].remaining = length
        switch type {
        case .data:
            // After an interim head only, which the parser can't tell from a final one (§4.1).
            guard streams[slot].hasFinalHead else { throw .connection(.frameUnexpected) }
            let remaining = streams[slot].remainingContent
            if remaining >= 0 {
                guard length <= remaining else { return reset(at: slot, .contentLengthMismatch) }
                streams[slot].remainingContent = remaining &- length
            }
            if length > 0 { idleFrames.count = Swift.max(0, idleFrames.count &- 16 &- length &>> 6) } else { try countIdleFrame() }
            streams[slot].phase = .data
        case .headers:
            guard !streams[slot].hasFinalHead || !streams[slot].isConnect else { throw .connection(.frameUnexpected) }
            // A field's representation is at most a few bytes more than the field: twice the limit is generous.
            guard length <= 2 &* options.maximumFieldSectionSize else { return reset(at: slot, .fieldSectionTooLarge) }
            streams[slot].phase = .fields
        // No push identifier was ever allowed (§7.2.5).
        case .pushPromise: throw .connection(.idError)
        default:
            try refuseWebTransportFrame(type)
            try countIdleFrame()
            streams[slot].phase = .unknown
        }
        return nil
    }

    /// The response's end, from the stream's.
    private mutating func receivedEnd(at slot: Int) -> Step {
        guard streams[slot].hasFinalHead else { return reset(at: slot, .malformedMessage) }
        guard streams[slot].remainingContent <= 0 else { return reset(at: slot, .contentLengthMismatch) }
        streams[slot].hasReceivedEnd = true
        removeIfDone(at: slot)
        return .end
    }

    /// The next open request GOAWAY refused, given up.
    private mutating func nextRefusedStream() -> Step? {
        guard let first = firstRefusedStream else { return nil }
        for slot in streams.indices where streams[slot].id != Stream.none && streams[slot].id >= first && !streams[slot].hasReceivedEnd {
            let stream = HTTP3StreamID(streams[slot].id)
            forget(at: slot)
            return .reset(stream, HTTP3StreamReset(cause: .goingAway, code: .requestCancelled))
        }
        return nil
    }

    // MARK: - Field sections

    /// Begins to decode a section that's all here, or leaves its stream blocked.
    private mutating func beginSection(at slot: Int) throws(HTTP3Error) -> Step {
        // Its bytes in the connection's own buffer, whose spans can be handed out; the empty one goes to the stream.
        swap(&section, &streams[slot].section)
        let id = streams[slot].id
        var isReady = false
        if !decoder.hasScratch { decoder.makeScratch() }
        do throws(QPACKError) {
            isReady = try decoder.begin(section.unread, stream: id)
        } catch {
            guard error == .decoderStreamFull else { throw error.http3Error }
            try moveDecoderInstructions()
            do throws(QPACKError) { isReady = try decoder.begin(section.unread, stream: id) } catch { throw error.http3Error }
        }
        guard isReady else {
            swap(&section, &streams[slot].section)
            streams[slot].phase = .blocked
            return .needsMore
        }
        streams[slot].phase = .header
        sectionSlot = slot
        sectionStream = id
        isDecoding = true
        response = HTTPResponseSection(isTrailers: streams[slot].hasFinalHead)
        guard response.isTrailers else { return .proceed }
        response.hasBegun = true
        return .trailers
    }

    /// What the decoder's step gave, where it's more than a field to hand on: a field to judge, the section's end, or an error. Connection
    /// errors fail the connection here.
    @_lifetime(&self)
    mutating func fieldStep(_ raw: DecodedField) throws(HTTP3Error) -> FieldStep {
        guard raw.status != DecodedField.end else { return endSection() }
        let cause: HTTP3StreamReset.Cause
        if raw.status < DecodedField.end {
            let field = HTTPDecodedField(raw, block: section.unread, decoder: &decoder)
            switch response.judge(name: field.name, value: field.value, knownName: field.knownName, charactersChecked: field.hasValidCharacters) {
            case .field: return .field(field.view)
            case let .status(status): return .head(status)
            case let .malformedFields(error): cause = .malformedFields(error)
            case .malformedMessage: cause = .malformedMessage
            }
        } else {
            let error = QPACKError(code: raw.status)
            guard error == .fieldSectionTooLarge else { throw fail(error.http3Error) }
            cause = .fieldSectionTooLarge
        }
        return .reset(resetSection(cause))
    }

    /// A section's end: a head's, or the trailers'.
    @_lifetime(&self)
    private mutating func endSection() -> FieldStep {
        if response.isTrailers {
            finishDecoding()
            return .proceed
        }
        guard response.hasBegun else { return .reset(resetSection(.malformedFields(.missingPseudoHeader))) }
        let slot = sectionSlot, status = response.status
        if status.code < 200 {
            streams[slot].interimCount &+= 1
            guard streams[slot].interimCount <= options.maximumInterimResponseCount else { return .reset(resetSection(.tooManyInterimResponses)) }
            finishDecoding()
            return .headEnd(HTTP3ResponseHead(status: status, contentLength: nil))
        }
        idleFrames.count = 0
        let length = response.bodyLength(isHead: streams[slot].isHead, isConnect: streams[slot].isConnect)
        streams[slot].hasFinalHead = true
        if streams[slot].isConnect { streams[slot].isConnect = status.code < 300 }
        streams[slot].parser.finalHeadersReceived()
        streams[slot].remainingContent = length ?? -1
        finishDecoding()
        return .headEnd(HTTP3ResponseHead(status: status, contentLength: length))
    }

    private mutating func finishDecoding() {
        isDecoding = false
        section.removeAll()
        // Its acknowledgment.
        writeDecoderInstructions()
    }

    private mutating func resetSection(_ cause: HTTP3StreamReset.Cause) -> HTTP3StreamReset {
        forget(at: sectionSlot)
        return HTTP3StreamReset(cause: cause, code: Self.code(for: cause))
    }

    // MARK: - The server's own streams

    /// (Out of line: inlined into `nextEvent`, it costs every request.)
    @inline(never)
    private mutating func advancePeerStream(_ id: UInt64, _ bytes: RawSpan, isFinished: Bool, _ consumed: inout Int) throws(HTTP3Error) -> Step {
        var index = peerStreamIndex(id)
        if index < 0 || peerStreams[index].kind == .unidentified || peerStreams[index].kind == .webTransport {
            if let step = try identify(id, &index, bytes, isFinished: isFinished, &consumed) { return step }
        }
        let step: Step
        switch peerStreams[index].kind {
        // (`identify` leaves neither.)
        case .unidentified, .webTransport, .unwanted:
            consumed = bytes.byteCount
            if isFinished { peerStreams.remove(at: index) }
            return .needsMore
        case .control: step = try advanceControl(at: index, bytes, &consumed)
        case .encoder:
            if !decoder.hasScratch { decoder.makeScratch() }
            // An instruction is at most about four times the table's capacity (a Huffman-coded insertion's strings).
            try Self.apply(bytes, &consumed, held: &encoderInstructions, limit: 4 * options.tableCapacity + 128, to: &decoder) { decoder, bytes throws(QPACKError) in
                try decoder.processEncoderStream(bytes)
            }
            writeDecoderInstructions()
            step = nextUnblockedStream()
        case .decoder:
            try Self.apply(bytes, &consumed, held: &decoderInstructions, limit: 64, to: &encoder) { encoder, bytes throws(QPACKError) in
                try encoder.processDecoderStream(bytes)
            }
            step = .needsMore
        }
        if isFinished, case .needsMore = step { throw .connection(.closedCriticalStream) }
        return step
    }

    /// What a stream that belongs to a WebTransport session begins with, if it goes both ways: a frame's type, but no frame.
    private static let webTransportSignal: UInt64 = 0x41

    /// What a new stream is, by its type, and whose, if it's a WebTransport session's. It has a place in the table only while there's something to remember: none
    /// before its first byte, nor once it's its session's.
    ///
    /// - Parameter index: Its place; -1 without one.
    /// - Returns: `nil` for one of the connection's own, whose place `index` is then.
    @inline(never)
    private mutating func identify(_ id: UInt64, _ index: inout Int, _ bytes: RawSpan, isFinished: Bool, _ consumed: inout Int) throws(HTTP3Error) -> Step? {
        if index < 0, bytes.isEmpty, !isFinished { return .needsMore }
        var stream = index < 0 ? PeerStream(id: id) : peerStreams[index]
        let goesBothWays = id & 2 == 0
        if stream.kind == .unidentified {
            let type = stream.header.take(1, from: bytes, &consumed)?.0
            stream.byteCount &+= UInt8(truncatingIfNeeded: consumed)
            guard let type else {
                guard isFinished else { return keep(stream, at: &index) ? .needsMore : try refusal(of: stream) }
                // An end before the type says nothing (§6.2). But a stream that goes both ways is still open the other.
                guard goesBothWays else { return forgetPeerStream(at: index) }
                return refuse(&stream, at: &index, .streamCreationError)
            }
            if goesBothWays {
                // No extension but WebTransport's lets the server open one, and it begins with this.
                guard type == Self.webTransportSignal else { throw .connection(.streamCreationError) }
                stream.kind = .webTransport
            } else {
                switch HTTP3UnidirectionalStreamType(rawValue: type) {
                case .control: stream.kind = .control
                case .qpackEncoder: stream.kind = .encoder
                case .qpackDecoder: stream.kind = .decoder
                // No push identifier was ever allowed (§4.6).
                case .push: throw .connection(.idError)
                case .webTransport where options.acceptsWebTransportStreams: stream.kind = .webTransport
                default:
                    try countIdleFrame()
                    return refuse(&stream, at: &index, .streamCreationError)
                }
            }
            if stream.kind.isCritical {
                let kind = stream.kind
                guard !peerStreams.contains(where: { $0.kind == kind }) else { throw .connection(.streamCreationError) }
                _ = keep(stream, at: &index)
                return nil
            }
        }
        // A WebTransport stream: after its session's identifier, it's not this connection's any more.
        let start = consumed, session = stream.header.take(1, from: bytes, &consumed)?.0
        stream.byteCount &+= UInt8(truncatingIfNeeded: consumed &- start)
        guard let session else {
            if isFinished { return refuse(&stream, at: &index, .messageError) }
            return keep(stream, at: &index) ? .needsMore : try refusal(of: stream)
        }
        guard HTTP3StreamID(session).isRequest else { throw .connection(.idError) }
        _ = forgetPeerStream(at: index)
        openedStream = HTTP3WebTransportStream(id: HTTP3StreamID(id), session: HTTP3StreamID(session), headerByteCount: Int(stream.byteCount), stopCode: stream.stopCode)
        return .webTransport
    }

    /// Remembers a stream in its place, or in a new one: that of the oldest unwanted one, if there's no other, whose end was never told.
    ///
    /// - Returns: Whether there was one. The connection's own streams always have.
    private mutating func keep(_ stream: PeerStream, at index: inout Int) -> Bool {
        if index >= 0 {
            peerStreams[index] = stream
            return true
        }
        if peerStreams.count >= Self.maximumPeerStreamCount {
            if let oldest = peerStreams.firstIndex(where: { $0.kind == .unwanted }) {
                peerStreams.remove(at: oldest)
            } else if !stream.kind.isCritical {
                return false
            }
        }
        index = peerStreams.count
        peerStreams.append(stream)
        return true
    }

    private mutating func forgetPeerStream(at index: Int) -> Step {
        if index >= 0 { peerStreams.remove(at: index) }
        return .needsMore
    }

    /// Has the transport stop a stream there's no place for: it's one of too many whose beginnings are cut. What can only be a session's has a code of its own
    /// (draft-ietf-webtrans-http3-17 §4.6).
    private mutating func refusal(of stream: PeerStream) throws(HTTP3Error) -> Step {
        try countIdleFrame()
        return .stopReceiving(stream.id & 2 == 0 || stream.kind == .webTransport ? .webTransportBufferedStreamRejected : .streamCreationError)
    }

    /// Has the transport stop a stream: it's told once, and remembered until its end.
    private mutating func refuse(_ stream: inout PeerStream, at index: inout Int, _ code: HTTP3ErrorCode) -> Step {
        stream.kind = .unwanted
        _ = keep(stream, at: &index)
        return .stopReceiving(code)
    }

    /// Nothing but a stream's first bytes may be what begins a WebTransport stream (draft-ietf-webtrans-http3-17 §4.3).
    private func refuseWebTransportFrame(_ type: HTTP3FrameType) throws(HTTP3Error) {
        if type.rawValue == Self.webTransportSignal, options.acceptsWebTransportStreams { throw .connection(.frameUnexpected) }
    }

    /// Where a stream of the server's is remembered; -1 if it isn't.
    private func peerStreamIndex(_ id: UInt64) -> Int {
        for index in peerStreams.indices where peerStreams[index].id == id { return index }
        return -1
    }

    /// The server stopped a stream of its own that goes both ways: told with its session, if there's a place to remember it.
    mutating func peerStreamStopped(_ id: UInt64, _ code: HTTP3ErrorCode) {
        guard id & 3 == 1, options.acceptsWebTransportStreams else { return }
        var index = peerStreamIndex(id), stream = index < 0 ? PeerStream(id: id) : peerStreams[index]
        guard stream.kind != .unwanted else { return }
        stream.stopCode = code
        _ = keep(stream, at: &index)
    }

    /// A stream of the server's was reset.
    mutating func peerStreamEnded(_ id: UInt64) throws(HTTP3Error) {
        guard let index = peerStreams.firstIndex(where: { $0.id == id }) else { return }
        switch peerStreams[index].kind {
        case .control, .encoder, .decoder: throw .connection(.closedCriticalStream)
        case .unidentified, .unwanted, .webTransport: peerStreams.remove(at: index)
        }
    }

    private mutating func advanceControl(at index: Int, _ bytes: RawSpan, _ consumed: inout Int) throws(HTTP3Error) -> Step {
        while true {
            guard let type = controlType else {
                guard let (type, length) = peerStreams[index].header.take(2, from: bytes, &consumed) else { return .needsMore }
                let frame = HTTP3FrameType(rawValue: type)
                try controlParser.begin(frame)
                // No push identifier was ever allowed (§7.2.3).
                if frame == .cancelPush { throw .connection(.idError) }
                try refuseWebTransportFrame(frame)
                guard !frame.isKnown || length <= UInt64(Self.maximumControlFrameSize) else { throw .connection(.excessiveLoad) }
                controlType = frame
                controlRemaining = Int(truncatingIfNeeded: length)
                continue
            }
            let count = Swift.min(controlRemaining, bytes.byteCount &- consumed)
            if type.isKnown {
                controlPayload.makeRoom(for: count)
                controlPayload.append(copying: bytes.extracting(consumed..<consumed &+ count))
            }
            consumed &+= count
            controlRemaining &-= count
            guard controlRemaining == 0 else { return .needsMore }
            controlType = nil
            let step = try receiveControlFrame(type)
            controlPayload.removeAll()
            if case .proceed = step { continue }
            return step
        }
    }

    /// A frame of the control stream that's all here.
    private mutating func receiveControlFrame(_ type: HTTP3FrameType) throws(HTTP3Error) -> Step {
        switch type {
        case .settings:
            var settings = HTTP3Settings()
            try HTTP3SettingsPayload(bytes: controlPayload.unread).apply(to: &settings)
            if let rememberedSettings, !settings.allows(rememberedSettings) { throw .connection(.settingsError) }
            peerSettings = settings
            hasPeerSettings = true
            // Never a request that waits for the server's decoder: it refers only to what that has acknowledged.
            encoder.setPeerSettings(maximumTableCapacity: peerSettings.qpackMaxTableCapacity, blockedStreams: 0)
            if encoder.tableCapacity > 0 { encoderOutput.bytes.reserveCapacity(encoder.tableCapacity &+ 256) }
            return .proceed
        case .goaway:
            try countIdleFrame()
            var payload = BigEndianBytesReader(controlPayload.unread)
            let first = try HTTP3FrameParser.integer(&payload, filling: true)
            // A request's stream, and never a later one than before (§5.2).
            guard HTTP3StreamID(first).isRequest, first <= firstRefusedStream ?? .max else { throw .connection(.idError) }
            firstRefusedStream = first
            hasRefusedStreams = true
            return .goingAway(HTTP3StreamID(first))
        default:
            try countIdleFrame()
            return .proceed
        }
    }

    /// Applies one of QPACK's instruction streams, keeping an instruction that's cut short in `held`, which has room for one of `limit` bytes from then on, until
    /// the rest comes.
    private static func apply<T: ~Copyable>(_ bytes: RawSpan, _ consumed: inout Int, held: inout ByteBuffer, limit: Int, to table: inout T,
                                            _ process: (inout T, RawSpan) throws(QPACKError) -> Int) throws(HTTP3Error) {
        do throws(QPACKError) {
            if held.isEmpty { consumed &+= try process(&table, bytes.extracting(droppingFirst: consumed)) }
            while consumed < bytes.byteCount {
                if held.capacity == 0 { held = ByteBuffer(capacity: limit) }
                let count = Swift.min(held.availableCapacity, bytes.byteCount &- consumed)
                // One longer than any that's valid.
                guard count > 0 else { throw T.self == QPACKDecoder.self ? .invalidEncoderInstruction : .invalidDecoderInstruction }
                held.append(copying: bytes.extracting(consumed..<consumed &+ count))
                consumed &+= count
                try held.consume(process(&table, held.unread))
            }
        } catch {
            throw error.http3Error
        }
    }

    private mutating func nextUnblockedStream() -> Step {
        while let id = decoder.nextUnblockedStream() {
            guard let slot = slot(of: id) else { continue }
            streams[slot].phase = .fields
            return .unblocked(HTTP3StreamID(id))
        }
        return .needsMore
    }

    // MARK: - Streams

    /// The open request on stream `id`.
    mutating func slot(of id: UInt64) -> Int? {
        // Nor is a place without a request found by its `Stream.none`.
        guard id & 3 == 0 else { return nil }
        if lastSlot < streams.count, streams[lastSlot].id == id { return lastSlot }
        guard let slot = nextSlot(of: id) else { return nil }
        lastSlot = slot
        return slot
    }

    /// Where a request is, searched from the place after the last one asked for: servers that send several responses at once take turns.
    private func nextSlot(of id: UInt64) -> Int? {
        let all = streams.span, next = Swift.min(lastSlot &+ 1, all.count)
        // Unsafe: places that aren't checked. Safe: `lastSlot` was one, never negative, so `next` is from 0 through the count.
        for slot in next..<all.count where unsafe all[unchecked: slot].id == id { return slot }
        for slot in 0..<next where unsafe all[unchecked: slot].id == id { return slot }
        return nil
    }

    /// A place for a request: one that's over, if there is one.
    mutating func takeSlot(for id: UInt64) -> Int {
        streamCount &+= 1
        for slot in streams.indices where streams[slot].id == Stream.none {
            streams[slot].reuse(id: id)
            lastSlot = slot
            return slot
        }
        streams.append(Stream(id: id))
        lastSlot = streams.count &- 1
        return lastSlot
    }

    /// Forgets a stream that ended both ways.
    mutating func removeIfDone(at slot: Int) {
        if streams[slot].hasReceivedEnd, streams[slot].hasSentEnd, streams[slot].output.isEmpty { release(at: slot) }
    }

    private mutating func release(at slot: Int) {
        streams[slot].id = Stream.none
        streams[slot].output.removeAll()
        streams[slot].section.removeAll()
        streamCount &-= 1
    }

    /// Forgets a stream whose response the server may still be sending.
    mutating func forget(at slot: Int) {
        if isDecoding, sectionSlot == slot {
            isDecoding = false
            section.removeAll()
        }
        if !streams[slot].hasReceivedEnd {
            // The server's encoder counts the fields it sent there until it's told (RFC 9204 §2.2.2.2).
            let id = streams[slot].id
            do throws(QPACKError) { try decoder.cancelStream(id) } catch {
                Self.move(from: &decoder, to: &decoderOutput.bytes)
                try? decoder.cancelStream(id)
            }
            writeDecoderInstructions()
        }
        release(at: slot)
    }

    /// Resets a stream for something the server did.
    private mutating func reset(at slot: Int, _ cause: HTTP3StreamReset.Cause) -> Step {
        let stream = HTTP3StreamID(streams[slot].id)
        forget(at: slot)
        return .reset(stream, HTTP3StreamReset(cause: cause, code: Self.code(for: cause)))
    }

    private static func code(for cause: HTTP3StreamReset.Cause) -> HTTP3ErrorCode {
        switch cause {
        case .fieldSectionTooLarge, .tooManyInterimResponses: .excessiveLoad
        default: .messageError
        }
    }

    /// Counts a frame that carried nothing.
    private mutating func countIdleFrame() throws(HTTP3Error) {
        guard idleFrames.count(upTo: options.maximumIdleFrameCount) else { throw .connection(.excessiveLoad) }
    }

    /// Ends the connection; the error to throw for it.
    mutating func fail(_ error: HTTP3Error) -> HTTP3Error {
        let code = switch error {
        case let .connection(code), let .stream(code): code
        }
        let error = HTTP3Error.connection(code)
        failure = error
        isDecoding = false
        return error
    }

    // MARK: - Output

    /// Queues what QPACK's decoder has to say, once what it said before was written: increments meanwhile add up to one.
    mutating func writeDecoderInstructions() {
        if decoderOutput.bytes.isEmpty, decoder.hasDecoderInstructions { Self.move(from: &decoder, to: &decoderOutput.bytes) }
    }

    /// Makes room in QPACK's decoder for more instructions, up to the limit on what waits.
    private mutating func moveDecoderInstructions() throws(HTTP3Error) {
        guard decoderOutput.bytes.unreadByteCount < options.maximumPendingReplyByteCount else { throw .connection(.excessiveLoad) }
        Self.move(from: &decoder, to: &decoderOutput.bytes)
    }

    private static func move(from decoder: inout QPACKDecoder, to output: inout ByteBuffer) {
        // All that the decoder's own buffer holds, and an increment.
        output.makeRoom(for: 1_040)
        output.fill { decoder.writeDecoderInstructions(into: &$0) }
    }

    /// Queues up to 64 bytes, written by `body`.
    static func append(to output: inout ByteBuffer, _ body: (inout BigEndianBytesWriter) throws(BytesError) -> Void) {
        output.makeRoom(for: 64)
        output.withFreeCapacity(byteCount: 64) { span, written in written = write(to: &span, body) }
    }

    /// Writes into room made for it; how many bytes.
    private static func write(to span: inout MutableRawSpan, _ body: (inout BigEndianBytesWriter) throws(BytesError) -> Void) -> Int {
        do throws(BytesError) {
            var writer = try BigEndianBytesWriter(&span, atByteOffset: 0)
            try body(&writer)
            return writer.byteOffset
        } catch {
            preconditionFailure("a frame longer than the room made for it")
        }
    }

    /// Encodes a field section of up to `bound` bytes into a HEADERS frame, the first of an empty `output`; what QPACK's encoder
    /// has to say goes into `instructions`, as far as there's room (it does without the table otherwise).
    static func appendHeaders(to output: inout ByteBuffer, instructions: inout ByteBuffer, encoder: inout QPACKEncoder, bound: Int,
                              _ encode: (inout QPACKEncoder, inout OutputRawSpan, inout OutputRawSpan) throws(QPACKError) -> Void) {
        // The frame's header goes right before the section, once its length is known: up to nine bytes.
        let headerRoom = 9
        output.makeRoom(for: headerRoom + bound)
        var unused = 0
        output.withFreeCapacity(byteCount: headerRoom + bound) { span, written in
            let byteCount = span.withOutputRawSpan(overwritingFrom: headerRoom) { section in
                instructions.fill { instructions in
                    do throws(QPACKError) { try encode(&encoder, &section, &instructions) } catch {
                        preconditionFailure("a field section longer than its bound")
                    }
                }
                return section.byteCount
            }
            // `!`: far below 2⁶².
            let headerByteCount = 1 + QUICVarint().byteCount(of: UInt64(byteCount))!
            unused = headerRoom - headerByteCount
            var header = span._mutatingExtracting(unused..<headerRoom)
            _ = write(to: &header) { writer throws(BytesError) in try HTTP3FrameWriter.writeHeader(.headers, length: byteCount, to: &writer) }
            written = headerRoom &+ byteCount
        }
        output.consume(unused)
    }
}
