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
        if count == 0, let (first, second, byteCount) = Self.read(integers, input.extracting(droppingFirst: consumed)) {
            consumed &+= byteCount
            return (first, second)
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
        case trailers
        case reset(HTTP3StreamReset)
        /// The section is done with, and no event is due.
        case proceed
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
        case 1: throw .connection(.streamCreationError)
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
            if length > 0 { idleFrameCount = Swift.max(0, idleFrameCount &- 16 &- length &>> 6) } else { try countIdleFrame() }
            streams[slot].phase = .data
        case .headers:
            // A field's representation is at most a few bytes more than the field: twice the limit is generous.
            guard length <= 2 &* options.maximumFieldSectionSize else { return reset(at: slot, .fieldSectionTooLarge) }
            streams[slot].phase = .fields
        // No push identifier was ever allowed (§7.2.5).
        case .pushPromise: throw .connection(.idError)
        default:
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
        isDecoding = true
        response = HTTPResponseSection(isTrailers: streams[slot].hasFinalHead)
        return .proceed
    }

    /// The next step of a whole section. Connection errors fail the connection here.
    @_lifetime(&self)
    mutating func fieldStep() throws(HTTP3Error) -> FieldStep {
        if response.isTrailers, !response.hasBegun {
            response.hasBegun = true
            return .trailers
        }
        // One field at a time, returned as decoded, or a verdict that ends the section.
        let cause: HTTP3StreamReset.Cause?
        do throws(QPACKError) {
            if let field = try decoder.next(in: section.unread) {
                switch response.judge(name: field.name, value: field.value, knownName: field.knownName, charactersChecked: field.hasValidCharacters) {
                case .field: return .field(field.view)
                case let .status(status): return .head(status)
                case let .malformedFields(error): cause = .malformedFields(error)
                case .malformedMessage: cause = .malformedMessage
                }
            } else {
                cause = nil
            }
        } catch {
            guard error == .fieldSectionTooLarge else { throw fail(error.http3Error) }
            cause = .fieldSectionTooLarge
        }
        if let cause { return .reset(resetSection(cause)) }
        return endSection()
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
        idleFrameCount = 0
        let length = response.bodyLength(isHead: streams[slot].isHead, isConnect: streams[slot].isConnect)
        streams[slot].hasFinalHead = true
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

    private mutating func advancePeerStream(_ id: UInt64, _ bytes: RawSpan, isFinished: Bool, _ consumed: inout Int) throws(HTTP3Error) -> Step {
        let index = try peerStreamIndex(id)
        if peerStreams[index].kind == .unidentified {
            guard let (type, _) = peerStreams[index].header.take(1, from: bytes, &consumed) else {
                // An end before the type says nothing (§6.2).
                if isFinished { peerStreams.remove(at: index) }
                return .needsMore
            }
            let kind: PeerStream.Kind
            switch HTTP3UnidirectionalStreamType(rawValue: type) {
            case .control: kind = .control
            case .qpackEncoder: kind = .encoder
            case .qpackDecoder: kind = .decoder
            // No push identifier was ever allowed (§4.6).
            case .push: throw .connection(.idError)
            default:
                try countIdleFrame()
                peerStreams[index].kind = .unwanted
                return .stopReceiving(.streamCreationError)
            }
            guard !peerStreams.contains(where: { $0.kind == kind }) else { throw .connection(.streamCreationError) }
            peerStreams[index].kind = kind
        }
        let step: Step
        switch peerStreams[index].kind {
        case .unidentified, .unwanted:
            consumed = bytes.byteCount
            if isFinished { peerStreams.remove(at: index) }
            return .needsMore
        case .control: step = try advanceControl(at: index, bytes, &consumed)
        case .encoder:
            try Self.apply(bytes, &consumed, held: &encoderInstructions, to: &decoder) { decoder, bytes throws(QPACKError) in
                try decoder.processEncoderStream(bytes)
            }
            writeDecoderInstructions()
            step = nextUnblockedStream()
        case .decoder:
            try Self.apply(bytes, &consumed, held: &decoderInstructions, to: &encoder) { encoder, bytes throws(QPACKError) in
                try encoder.processDecoderStream(bytes)
            }
            step = .needsMore
        }
        if isFinished, case .needsMore = step { throw .connection(.closedCriticalStream) }
        return step
    }

    private mutating func peerStreamIndex(_ id: UInt64) throws(HTTP3Error) -> Int {
        for index in peerStreams.indices where peerStreams[index].id == id { return index }
        if peerStreams.count == Self.maximumPeerStreamCount {
            // The oldest unwanted one's end was never told: forgotten.
            guard let oldest = peerStreams.firstIndex(where: { $0.kind == .unwanted }) else { throw .connection(.excessiveLoad) }
            peerStreams.remove(at: oldest)
        }
        peerStreams.append(PeerStream(id: id))
        return peerStreams.count &- 1
    }

    /// A stream of the server's was reset.
    mutating func peerStreamEnded(_ id: UInt64) throws(HTTP3Error) {
        guard let index = peerStreams.firstIndex(where: { $0.id == id }) else { return }
        switch peerStreams[index].kind {
        case .control, .encoder, .decoder: throw .connection(.closedCriticalStream)
        case .unidentified, .unwanted: peerStreams.remove(at: index)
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

    /// Applies one of QPACK's instruction streams, keeping an instruction that's cut short in `held` until the rest comes.
    private static func apply<T: ~Copyable>(_ bytes: RawSpan, _ consumed: inout Int, held: inout ByteBuffer, to table: inout T,
                                            _ process: (inout T, RawSpan) throws(QPACKError) -> Int) throws(HTTP3Error) {
        do throws(QPACKError) {
            if held.isEmpty { consumed &+= try process(&table, bytes.extracting(droppingFirst: consumed)) }
            while consumed < bytes.byteCount {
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
        for slot in streams.indices where streams[slot].id == id {
            lastSlot = slot
            return slot
        }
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
        idleFrameCount &+= 1
        guard idleFrameCount <= options.maximumIdleFrameCount else { throw .connection(.excessiveLoad) }
    }

    /// Ends the connection; the error to throw for it.
    mutating func fail(_ error: HTTP3Error) -> HTTP3Error {
        let code = switch error {
        case let .connection(code), let .stream(code): code
        }
        let error = HTTP3Error.connection(code)
        failure = error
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
