import Bytes
import BytesTestSupport
import Testing
import WebSocket

let testKey: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]

/// A frame, right or wrong, byte by byte as RFC 6455 §5.2 has it.
func frame(_ first: UInt8, _ payload: [UInt8] = [], mask: [UInt8]? = nil, lengthBytes: Int? = nil) -> [UInt8] {
    let count = payload.count
    let lengthBytes = lengthBytes ?? (count < 126 ? 0 : count < 65_536 ? 2 : 8)
    var bytes = [first, (mask == nil ? 0 : 0x80) | (lengthBytes == 0 ? UInt8(count) : lengthBytes == 2 ? 126 : 127)]
    for index in (0..<lengthBytes).reversed() { bytes.append(UInt8(truncatingIfNeeded: count >> (index * 8))) }
    bytes += mask ?? []
    bytes += zip(payload, 0...).map { byte, index in byte ^ (mask?[index % 4] ?? 0) }
    return bytes
}

func close(_ code: UInt16, _ reason: String = "") -> [UInt8] { [UInt8(code >> 8), UInt8(code & 0xFF)] + Array(reason.utf8) }

/// What a connection makes of `input`, given in pieces of these sizes (the last one again and again).
func receive(_ input: [UInt8], pieces: [Int] = [.max], by connection: inout WebSocketConnection, sending: Bool = true) -> Received {
    var result = Received()
    var partial: (kind: WebSocketMessageKind, bytes: [UInt8], isCompressed: Bool)?
    /// Whether to go on with the piece.
    func take(_ event: borrowing WebSocketEvent, _ connection: borrowing WebSocketConnection) -> Bool {
        switch event {
        case let .message(part):
            if part.isFirst {
                if partial != nil { Issue.record("a message in a message") }
                partial = (part.kind, [], part.isCompressed)
            }
            if partial?.kind != part.kind || partial?.isCompressed != part.isCompressed { Issue.record("a message that changes") }
            partial?.bytes += [UInt8](copying: part.bytes)
            if part.isLast, let message = partial {
                result.items.append(.message(message.kind, message.bytes, isCompressed: message.isCompressed))
                partial = nil
            }
        case .ping: result.items.append(.ping([UInt8](copying: connection.controlPayload)))
        case .pong: result.items.append(.pong([UInt8](copying: connection.controlPayload)))
        case let .close(code): result.items.append(.close(code?.rawValue, [UInt8](copying: connection.controlPayload)))
        case .needsMore: return false
        }
        return true
    }
    var start = 0, index = 0
    do throws(WebSocketError) {
        while start < input.count {
            let end = start + min(pieces[min(index, pieces.count - 1)], input.count - start)
            index += 1
            var piece = Array(input[start..<end])
            start = end
            if connection.role == .client {
                var bytes = piece.span.bytes
                while try take(connection.next(in: &bytes), connection) {}
                if bytes.byteCount != 0 { Issue.record("bytes left over") }
            } else {
                var span = piece.mutableSpan
                var bytes = span.mutableBytes
                while try take(connection.next(in: &bytes), connection) {}
                if bytes.byteCount != 0 { Issue.record("bytes left over") }
            }
            if sending { _ = output(of: &connection) }
        }
    } catch {
        result.error = error
        // Again, and nothing else.
        #expect(connection.failure == error && connection.isClosed)
    }
    return result
}

func receive(_ input: [UInt8], pieces: [Int] = [.max], role: WebSocketRole = .client, options: WebSocketOptions = WebSocketOptions()) -> Received {
    var connection = WebSocketConnection(role: role, options: options)
    return receive(input, pieces: pieces, by: &connection)
}

/// All a connection has to send, a segment at a time, `body` standing for the caller's bytes.
func output(of connection: inout WebSocketConnection, body: [UInt8] = []) -> [UInt8] {
    var result: [UInt8] = [], bodyStart = 0
    for index in 0..<connection.segmentCount {
        let segment = connection.segment(at: index)
        result += [UInt8](copying: segment.bytes)
        result += body[bodyStart..<bodyStart + segment.callerByteCount]
        bodyStart += segment.callerByteCount
    }
    #expect(connection.outputByteCount == result.count)
    #expect(connection.didSend(result.count) == bodyStart)
    #expect(!connection.hasOutput || connection.outputByteCount <= 131)
    return result
}
