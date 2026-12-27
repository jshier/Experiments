import Bytes
import WebSocket

/// What a connection made of what it received, however it was cut.
struct Received: Equatable {
    enum Item: Equatable {
        case message(WebSocketMessageKind, [UInt8], isCompressed: Bool)
        case ping([UInt8]), pong([UInt8])
        case close(UInt16?, [UInt8])
    }

    var items: [Item] = []
    var error: WebSocketError?
}

/// RFC 6455's receiver as plainly as it can be written: all bytes at once, a frame after the other, everything copied, text checked by the standard library.
struct ReferenceParser {
    var role: WebSocketRole
    var options = WebSocketOptions()

    func parse(_ bytes: [UInt8]) -> Received {
        var result = Received()
        do throws(WebSocketError) { try parse(bytes, into: &result) } catch { result.error = error }
        return result
    }

    private func parse(_ bytes: [UInt8], into result: inout Received) throws(WebSocketError) {
        var rest = bytes[...]
        var message: (kind: WebSocketMessageKind, bytes: [UInt8], isCompressed: Bool)?
        while rest.count >= 2 {
            let first = rest.removeFirst(), second = rest.removeFirst()
            var lengthBytes = 0
            if second & 0x7F == 126 { lengthBytes = 2 }
            if second & 0x7F == 127 { lengthBytes = 8 }
            let isMasked = second >= 0x80
            guard rest.count >= lengthBytes + (isMasked ? 4 : 0) else { return }
            var length = UInt64(second & 0x7F)
            if lengthBytes > 0 { length = rest.prefix(lengthBytes).reduce(0) { $0 << 8 | UInt64($1) } }
            rest.removeFirst(lengthBytes)
            let key = isMasked ? Array(rest.prefix(4)) : [0, 0, 0, 0]
            if isMasked { rest.removeFirst(4) }

            let opcode = first % 16, isFinal = first >= 0x80, isCompressed = first / 64 % 2 == 1
            if first / 16 % 4 != 0 { throw .reservedBits }
            if isCompressed, !options.allowsCompressedMessages || opcode == 0 || opcode > 2 { throw .reservedBits }
            if isMasked, role == .client { throw .maskedFrame }
            if !isMasked, role == .server { throw .unmaskedFrame }
            if lengthBytes == 2, length < 126 { throw .invalidLength }
            if lengthBytes == 8, length < 65_536 || length >= 1 << 63 { throw .invalidLength }

            if opcode >= 8 {
                if opcode > 10 { throw .unknownOpcode }
                if !isFinal || length > 125 { throw .invalidControlFrame }
                guard rest.count >= Int(length) else { return }
                let payload = zip(rest.prefix(Int(length)), 0...).map { $0 ^ key[$1 % 4] }
                rest.removeFirst(Int(length))
                switch opcode {
                case 9: result.items.append(.ping(payload))
                case 10: result.items.append(.pong(payload))
                default:
                    if payload.isEmpty { result.items.append(.close(nil, [])); return }
                    if payload.count == 1 { throw .invalidClose }
                    let code = UInt16(payload[0]) * 256 + UInt16(payload[1]), reason = Array(payload[2...])
                    let isKnown = [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014].contains(code)
                    if !isKnown, code < 3000 || code > 4999 { throw .invalidClose }
                    if String(validating: reason, as: UTF8.self) == nil { throw .invalidText }
                    result.items.append(.close(code, reason))
                    return
                }
                continue
            }
            if opcode > 2 { throw .unknownOpcode }
            if opcode == 0, message == nil { throw .unexpectedContinuation }
            if opcode != 0, message != nil { throw .unfinishedMessage }
            var current = message ?? (opcode == 1 ? .text : .binary, [], isCompressed)
            if length > UInt64(options.maximumMessageByteCount - current.bytes.count) { throw .messageTooBig }
            let isWhole = rest.count >= Int(length)
            let payload = rest.prefix(Int(length))
            current.bytes += zip(payload, 0...).map { $0 ^ key[$1 % 4] }
            rest.removeFirst(payload.count)
            if current.kind == .text, !current.isCompressed {
                let isValid = isWhole && isFinal ? String(validating: current.bytes, as: UTF8.self) != nil : Self.canBecomeText(current.bytes)
                if !isValid { throw .invalidText }
            }
            guard isWhole else { return }
            message = isFinal ? nil : current
            if isFinal { result.items.append(.message(current.kind, current.bytes, isCompressed: current.isCompressed)) }
        }
    }

    /// Whether some bytes after these make them valid UTF-8: tried.
    static func canBecomeText(_ bytes: [UInt8]) -> Bool {
        if String(validating: bytes, as: UTF8.self) != nil { return true }
        for cut in 1...3 where cut <= bytes.count {
            guard String(validating: bytes.dropLast(cut), as: UTF8.self) != nil else { continue }
            let tail = Array(bytes.suffix(cut)), more: [UInt8] = [0x80, 0x90, 0xA0]
            for second in more {
                for candidate in [tail + [second], tail + [second, 0x80], tail + [second, 0x80, 0x80]]
                    where String(validating: candidate, as: UTF8.self)?.unicodeScalars.count == 1 {
                    return true
                }
            }
        }
        return false
    }
}
