import Bytes
import BytesTestSupport
import Testing
import WebSocket

struct WebSocketReceivingTests {
    private static let hello = Array("Hello".utf8)

    /// RFC 6455 §5.7, as printed.
    @Test func `the RFC's examples`() {
        #expect(receive([0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F]).items == [.message(.text, Self.hello, isCompressed: false)])
        #expect(receive([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58], role: .server).items
            == [.message(.text, Self.hello, isCompressed: false)])
        #expect(receive([0x01, 0x03, 0x48, 0x65, 0x6C, 0x80, 0x02, 0x6C, 0x6F]).items == [.message(.text, Self.hello, isCompressed: false)])
        #expect(receive([0x89, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F]).items == [.ping(Self.hello)])
        #expect(receive([0x8A, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58], role: .server).items == [.pong(Self.hello)])
        let small = SampleBytes.random(256), large = SampleBytes.random(65_536)
        #expect(receive([0x82, 0x7E, 0x01, 0x00] + small).items == [.message(.binary, small, isCompressed: false)])
        #expect(receive([0x82, 0x7F, 0, 0, 0, 0, 0, 1, 0, 0] + large).items == [.message(.binary, large, isCompressed: false)])
    }

    struct Rule: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var input: [UInt8]
        var error: WebSocketError
        var code: UInt16
        var role = WebSocketRole.client

        init(_ name: String, _ input: [UInt8], _ error: WebSocketError, _ code: UInt16, role: WebSocketRole = .client) {
            (testDescription, self.input, self.error, self.code, self.role) = (name, input, error, code, role)
        }
    }

    /// Every way to break the protocol, and what the peer is told (RFC 6455 §5, §7.4, §8.1).
    @Test(arguments: [
        Rule("RSV1 without an extension", frame(0xC1, hello), .reservedBits, 1002),
        Rule("RSV2", frame(0xA1, hello), .reservedBits, 1002),
        Rule("RSV3", frame(0x91, hello), .reservedBits, 1002),
        Rule("RSV1 on a ping", frame(0xC9), .reservedBits, 1002),
        Rule("opcode 3", frame(0x83), .unknownOpcode, 1002),
        Rule("opcode 7", frame(0x87, hello), .unknownOpcode, 1002),
        Rule("opcode 11", frame(0x8B), .unknownOpcode, 1002),
        Rule("opcode 15", frame(0x8F), .unknownOpcode, 1002),
        Rule("a server's mask", frame(0x81, hello, mask: testKey), .maskedFrame, 1002),
        Rule("a server's masked ping", frame(0x89, mask: testKey), .maskedFrame, 1002),
        Rule("a client's frame without a mask", frame(0x81, hello), .unmaskedFrame, 1002, role: .server),
        Rule("a client's ping without a mask", frame(0x89), .unmaskedFrame, 1002, role: .server),
        Rule("125 in 16 bits", frame(0x82, [UInt8](repeating: 1, count: 125), lengthBytes: 2), .invalidLength, 1002),
        Rule("0 in 16 bits", frame(0x82, lengthBytes: 2), .invalidLength, 1002),
        Rule("65535 in 64 bits", frame(0x82, [UInt8](repeating: 1, count: 65_535), lengthBytes: 8), .invalidLength, 1002),
        Rule("a length of 2^63", [0x82, 127, 0x80, 0, 0, 0, 0, 0, 0, 0], .invalidLength, 1002),
        Rule("a length of 2^64 - 1", [0x82, 127] + [UInt8](repeating: 0xFF, count: 8), .invalidLength, 1002),
        Rule("a length of 2^63 - 1", [0x82, 127, 0x7F] + [UInt8](repeating: 0xFF, count: 7), .messageTooBig, 1009),
        Rule("a ping in fragments", frame(0x09), .invalidControlFrame, 1002),
        Rule("a pong in fragments", frame(0x0A), .invalidControlFrame, 1002),
        Rule("a Close in fragments", frame(0x08, close(1000)), .invalidControlFrame, 1002),
        Rule("a ping of 126 bytes", frame(0x89, [UInt8](repeating: 1, count: 126)), .invalidControlFrame, 1002),
        Rule("a Close of 126 bytes", frame(0x88, close(1000) + [UInt8](repeating: 0x61, count: 124)), .invalidControlFrame, 1002),
        Rule("a continuation of nothing", frame(0x80, hello), .unexpectedContinuation, 1002),
        Rule("a continuation of nothing, not the last", frame(0x00, hello), .unexpectedContinuation, 1002),
        Rule("a continuation after the last", frame(0x01) + frame(0x80) + frame(0x80), .unexpectedContinuation, 1002),
        Rule("a message in a message", frame(0x01, hello) + frame(0x81, hello), .unfinishedMessage, 1002),
        Rule("a fragment of another message", frame(0x02, hello) + frame(0x01, hello), .unfinishedMessage, 1002),
        Rule("a Close with one byte", frame(0x88, [3]), .invalidClose, 1002),
        Rule("a Close whose words aren't UTF-8", frame(0x88, close(1000) + [0xFF]), .invalidText, 1007),
        Rule("a Close whose words end in a character", frame(0x88, close(1000) + [0xE2, 0x82]), .invalidText, 1007),
        Rule("text that isn't UTF-8", frame(0x81, hello + [0xC0, 0xAF]), .invalidText, 1007),
        Rule("text that ends in a character", frame(0x81, hello + [0xE2, 0x82]), .invalidText, 1007),
        Rule("text that ends in a character, in fragments", frame(0x01, hello + [0xE2]) + frame(0x80, [0x82]), .invalidText, 1007),
        Rule("text whose last fragment is empty", frame(0x01, hello + [0xE2]) + frame(0x80), .invalidText, 1007),
        Rule("a surrogate, cut", frame(0x01, [0xED]) + frame(0x80, [0xA0, 0x80]), .invalidText, 1007),
        // Known before the character is all there (Autobahn's 6.4).
        Rule("past U+10FFFF, begun", frame(0x01, [0xF4, 0x90]), .invalidText, 1007),
        Rule("an overlong form, begun", frame(0x01, [0xC0]), .invalidText, 1007),
        Rule("text that isn't UTF-8, from a client", frame(0x81, [0xFF], mask: testKey), .invalidText, 1007, role: .server),
        Rule("long text that isn't UTF-8, from a client", frame(0x81, [UInt8](repeating: 0x61, count: 70_000) + [0xFF], mask: testKey), .invalidText, 1007, role: .server),
    ]) func rules(_ rule: Rule) {
        for pieces in [[Int.max], [1], [2, 3]] {
            var connection = WebSocketConnection(role: rule.role)
            let received = receive(rule.input, pieces: pieces, by: &connection)
            #expect(received.error == rule.error)
            #expect(connection.failure?.closeCode.rawValue == rule.code)
            // The peer is told, and nothing else is said after that.
            var sent = output(of: &connection)
            if rule.role == .client { sent = unmasked(sent) }
            #expect(sent == frame(0x88, close(rule.code)))
            #expect(throws: WebSocketSendError.closing) { try connection.send("late") }
            #expect(connection.hasSentClose && !connection.hasReceivedClose)
            // Every later call throws it again.
            #expect(receive([0], by: &connection).error == rule.error)
            #expect(connection.hasOutput == false)
        }
        #expect(ReferenceParser(role: rule.role).parse(rule.input).error == rule.error)
    }

    /// The one frame a client sent, without its mask.
    private func unmasked(_ bytes: [UInt8]) -> [UInt8] {
        [bytes[0], bytes[1] & 0x7F] + zip(bytes[6...], 0...).map { $0 ^ bytes[2 + $1 % 4] }
    }

    @Test func `close codes`() {
        for code in UInt16(0)...UInt16.max {
            let received = receive(frame(0x88, close(code, "why")))
            switch code {
            case 1000...1003, 1007...1014, 3000...4999: if received.items == [.close(code, Array("why".utf8))], received.error == nil { continue }
            default: if received.items.isEmpty, received.error == .invalidClose { continue }
            }
            Issue.record("\(code): \(received)")
        }
    }

    /// The payload's bytes on both sides of every length's form, in both directions, and just past the limit.
    @Test func `lengths`() {
        var options = WebSocketOptions()
        options.maximumMessageByteCount = 65_600
        for count in Array(0...300) + [65_534, 65_535, 65_536, 65_537, 65_599, 65_600] {
            let payload = SampleBytes.random(count, seed: UInt64(count))
            #expect(receive(frame(0x82, payload), options: options).items == [.message(.binary, payload, isCompressed: false)])
            #expect(receive(frame(0x82, payload, mask: testKey), role: .server, options: options).items == [.message(.binary, payload, isCompressed: false)])
        }
        let tooMuch = SampleBytes.random(65_601)
        #expect(receive(frame(0x82, tooMuch), options: options).error == .messageTooBig)
        // The header is enough to know.
        #expect(receive(Array(frame(0x82, tooMuch)[..<10]), options: options).error == .messageTooBig)
        #expect(receive(frame(0x02, Array(tooMuch[..<600])) + frame(0x80, Array(tooMuch[600...]))[..<10], options: options).error == .messageTooBig)
        options.maximumMessageByteCount = 5
        #expect(receive(frame(0x81, Self.hello), options: options).error == nil)
        #expect(receive(frame(0x81, Self.hello + [0x21]), options: options).error == .messageTooBig)
    }

    /// A conversation with everything in it.
    private static func conversation(mask: [UInt8]?) -> [UInt8] {
        let text = Array("κόσμε, 𝄞 and ASCII; ".utf8)
        var bytes = frame(0x81, hello, mask: mask) + frame(0x89, [1, 2, 3], mask: mask) + frame(0x82, SampleBytes.random(130), mask: mask)
        // A message cut inside characters, with a ping between.
        bytes += frame(0x01, Array(text[..<3]), mask: mask) + frame(0x00, mask: mask) + frame(0x89, mask: mask) + frame(0x00, Array(text[3..<17]), mask: mask)
        bytes += frame(0x8A, SampleBytes.random(125), mask: mask) + frame(0x80, Array(text[17...]), mask: mask)
        bytes += frame(0x81, mask: mask) + frame(0x82, mask: mask) + frame(0x81, text + text + text + text + text + text + text, mask: mask)
        return bytes + frame(0x88, close(1001, "ça va"), mask: mask) + frame(0x81, hello, mask: mask)
    }

    @Test(arguments: [WebSocketRole.client, .server]) func `cut at every byte, and a byte at a time`(role: WebSocketRole) {
        let input = Self.conversation(mask: role == .server ? testKey : nil)
        let expected = ReferenceParser(role: role).parse(input)
        #expect(expected.items.count == 10 && expected.error == nil)
        #expect(receive(input, role: role) == expected)
        for cut in 1..<input.count where receive(input, pieces: [cut, .max], role: role) != expected {
            Issue.record("cut at \(cut)")
        }
        for size in 1...20 where receive(input, pieces: [size], role: role) != expected {
            Issue.record("\(size) at a time")
        }
        // And ended everywhere: what's come is given.
        for end in 0..<input.count where receive(Array(input[..<end]), role: role) != ReferenceParser(role: role).parse(Array(input[..<end])) {
            Issue.record("ended at \(end)")
        }
    }

    /// Random frames, right and wrong, then bytes changed at random: the same as the reference, in pieces of any size.
    @Test(arguments: [WebSocketRole.client, .server], [false, true]) func `random frames, against the reference`(role: WebSocketRole, compressed: Bool) {
        var generator = SplitMix64(seed: role == .client ? 1 : 2)
        var options = WebSocketOptions()
        options.maximumMessageByteCount = 2_000
        options.allowsCompressedMessages = compressed
        let reference = ReferenceParser(role: role, options: options)
        var errors: Set<WebSocketError> = [], messages = 0
        let characters = ["a", "é", "€", "𝄞", "\u{7FF}", "\u{800}", "\u{FFFF}", "\u{10FFFF}", "\0"]
        for round in 0..<3_000 {
            var input: [UInt8] = [], isOpen = false
            for _ in 0..<Int.random(in: 1...12, using: &generator) {
                var payload: [UInt8] = []
                let count = [0, 1, 5, 40, 124, 125, 126, 127, 300, 900].randomElement(using: &generator)!
                while payload.count < count { payload += Array(characters.randomElement(using: &generator)!.utf8) }
                let mask: [UInt8]? = role == .server ? (0..<4).map { _ in UInt8.random(in: 0...255, using: &generator) } : nil
                let rsv: UInt8 = compressed && Bool.random(using: &generator) ? 0x40 : 0
                switch Int.random(in: 0..<10, using: &generator) {
                case 0: input += frame(0x89, Array(payload.prefix(125)), mask: mask)
                case 1: input += frame(0x8A, Array(payload.prefix(125)), mask: mask)
                case 2 where round % 4 == 0: input += frame(0x88, close(1000) + payload.prefix(9), mask: mask)
                case 3...6:
                    // Cut wherever it is, characters too.
                    let isLast = Bool.random(using: &generator)
                    let first: UInt8 = isOpen ? 0 : (Bool.random(using: &generator) ? 1 : 2) | rsv
                    input += frame((isLast ? 0x80 : 0) | first, Array(payload.prefix(count)), mask: mask)
                    isOpen = !isLast
                default:
                    if isOpen { input += frame(0x80, payload, mask: mask) } else { input += frame((Bool.random(using: &generator) ? 0x81 : 0x82) | rsv, payload, mask: mask) }
                    isOpen = false
                }
            }
            if round % 2 == 1 {
                for _ in 0..<Int.random(in: 1...3, using: &generator) {
                    let index = Int.random(in: 0..<input.count, using: &generator)
                    input[index] = Bool.random(using: &generator) ? UInt8.random(in: 0...255, using: &generator) : input[index] ^ (1 << UInt8.random(in: 0..<8, using: &generator))
                }
            }
            let expected = reference.parse(input)
            if let error = expected.error { errors.insert(error) }
            messages += expected.items.count
            let sizes = (0..<8).map { _ in Int.random(in: 1...400, using: &generator) }
            for pieces in [[.max], sizes, [Int.random(in: 1...20, using: &generator)]] where receive(input, pieces: pieces, role: role, options: options) != expected {
                Issue.record("round \(round), pieces \(pieces): \(receive(input, pieces: pieces, role: role, options: options)) for \(expected)")
            }
        }
        // The input was worth it.
        #expect(messages > 5_000 && errors.count >= 7, "\(messages) items, \(errors)")
    }

    /// Every character's first and last bytes, and every cut within: as the standard library has it.
    @Test func `text cut everywhere`() {
        var generator = SplitMix64(seed: 5)
        for _ in 0..<20_000 {
            var bytes: [UInt8] = []
            for _ in 0..<Int.random(in: 1...3, using: &generator) {
                bytes += [[0x61], [0xC2, 0x80], [0xDF, 0xBF], [0xE0, 0xA0, 0x80], [0xED, 0x9F, 0xBF], [0xEE, 0x80, 0x80], [0xF0, 0x90, 0x80, 0x80], [0xF4, 0x8F, 0xBF, 0xBF]]
                    .randomElement(using: &generator)!
            }
            if Bool.random(using: &generator) { bytes[Int.random(in: 0..<bytes.count, using: &generator)] = [0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC1, 0xE0, 0xED, 0xF0, 0xF4, 0xF5, 0xFF].randomElement(using: &generator)! }
            let input = frame(0x81, bytes), expected = ReferenceParser(role: .client).parse(input)
            for cut in 2...input.count where receive(input, pieces: [cut, .max]) != expected { Issue.record("\(bytes) cut at \(cut - 2)") }
        }
    }

    @Test func `compressed messages are marked, and their text isn't checked`() throws {
        var options = WebSocketOptions()
        options.allowsCompressedMessages = true
        let received = receive(frame(0x41, [0xFF, 0xFE]) + frame(0x89) + frame(0x80, [0xFF]) + frame(0x81, Self.hello), options: options)
        #expect(received.items == [.ping([]), .message(.text, [0xFF, 0xFE, 0xFF], isCompressed: true), .message(.text, Self.hello, isCompressed: false)])
        #expect(receive(frame(0x41) + frame(0xC0), options: options).error == .reservedBits)
        #expect(receive(frame(0xC9), options: options).error == .reservedBits)
        var connection = WebSocketConnection(role: .server, options: options)
        try connection.send(([1, 2] as [UInt8]).span.bytes, as: .text, isCompressed: true)
        try connection.sendFragment(([3] as [UInt8]).span.bytes, as: .binary, isLast: false, isCompressed: true)
        try connection.sendFragment(([4] as [UInt8]).span.bytes, as: .binary, isLast: true, isCompressed: true)
        #expect(output(of: &connection) == frame(0xC1, [1, 2]) + frame(0x42, [3]) + frame(0x80, [4]))
    }

    @Test func `frames that carry nothing are counted`() {
        var options = WebSocketOptions()
        options.maximumIdleFrameCount = 10
        for idle in [frame(0x89), frame(0x8A, Self.hello), frame(0x00)] {
            let start = frame(0x02, [1]), ten = Array(repeatElement(idle, count: 10).joined())
            #expect(receive(start + ten, options: options).error == nil)
            #expect(receive(start + ten + idle, options: options).error == .tooManyIdleFrames)
            // 64 bytes earn one back, and only one.
            #expect(receive(start + ten + frame(0x00, [UInt8](repeating: 1, count: 64)) + idle, options: options).error == nil)
            #expect(receive(start + ten + frame(0x00, [UInt8](repeating: 1, count: 64)) + idle + idle, options: options).error == .tooManyIdleFrames)
        }
        let ten = Array(repeatElement(frame(0x89), count: 10).joined())
        #expect(receive(ten + frame(0x82, [UInt8](repeating: 1, count: 640)) + ten, options: options).error == nil)
        #expect(receive(ten + frame(0x82, [UInt8](repeating: 1, count: 576)) + ten, options: options).error == .tooManyIdleFrames)
    }

    /// Ten a second, whether the time is told once or every few milliseconds, and nothing saved up.
    @Test func `time earns them back`() {
        var options = WebSocketOptions()
        options.maximumIdleFrameCount = 10
        let ping = frame(0x89), ten = Array(repeatElement(ping, count: 10).joined()), start = ContinuousClock.now
        /// How many pings are accepted after ten, and the time as `steps` tell it.
        func accepted(_ steps: [Duration]) -> Int {
            var connection = WebSocketConnection(role: .client, options: options)
            connection.passTime(to: start)
            #expect(receive(ten, by: &connection).error == nil)
            for step in steps { connection.passTime(to: start + step) }
            var count = 0
            while count < 100, receive(ping, by: &connection).error == nil { count += 1 }
            return count
        }
        #expect(accepted([]) == 0)
        #expect(accepted([.milliseconds(99)]) == 0)
        #expect(accepted([.milliseconds(100)]) == 1)
        #expect(accepted([.milliseconds(799)]) == 7)
        #expect(accepted([.seconds(1)]) == 10)
        #expect(accepted([.seconds(3600)]) == 10)
        #expect(accepted((1...799).map { .milliseconds($0) }) == 7)
        #expect(accepted((1...30).map { .milliseconds($0 * 30) }) == 9)
        // Back in time, or the same twice.
        #expect(accepted([.milliseconds(500), .milliseconds(-500), .milliseconds(500)]) == 5)
        #expect(accepted([.seconds(1 << 60)]) == 10)

        // Without a first call before them, the time before isn't known.
        var connection = WebSocketConnection(role: .client, options: options)
        #expect(receive(ten, by: &connection).error == nil)
        connection.passTime(to: start)
        #expect(receive(ping, by: &connection).error == .tooManyIdleFrames)
    }

    /// Short messages earn what long ones do; pongs that were asked for cost nothing, and only those.
    @Test func `what isn't idle`() throws {
        var options = WebSocketOptions()
        options.maximumIdleFrameCount = 10
        // 32 bytes twice for each pong.
        let short = frame(0x81, [UInt8](repeating: 0x61, count: 32)), idle = frame(0x8A)
        let ten = Array(repeatElement(idle, count: 10).joined())
        #expect(receive(ten + Array(repeatElement(short + short + idle, count: 100).joined()), options: options).error == nil)
        #expect(receive(ten + Array(repeatElement(short + idle, count: 100).joined()), options: options).error == .tooManyIdleFrames)
        // Nothing is saved up.
        #expect(receive(Array(repeatElement(short, count: 100).joined()) + ten + idle, options: options).error == .tooManyIdleFrames)
        #expect(receive(idle + short + short + short + ten + idle, options: options).error == .tooManyIdleFrames)

        var connection = WebSocketConnection(role: .client, options: options)
        for _ in 0..<100 {
            try connection.sendPing()
            _ = output(of: &connection)
            #expect(receive(idle, by: &connection).error == nil)
        }
        #expect(receive(ten, by: &connection).error == nil)
        #expect(receive(idle, by: &connection).error == .tooManyIdleFrames)
    }

    @Test func `empty messages are messages`() {
        var options = WebSocketOptions()
        options.maximumIdleFrameCount = 10
        #expect(receive(Array(repeatElement(frame(0x81), count: 100).joined()), options: options).error == nil)
    }

    /// The rest of a frame's length, for those who want to make room.
    @Test func `what's left of a frame`() throws {
        var connection = WebSocketConnection(role: .client)
        let input = frame(0x82, SampleBytes.random(1_000))
        let start = Array(input[..<104])
        var bytes = start.span.bytes
        #expect(connection.remainingFrameByteCount == 0)
        _ = try connection.next(in: &bytes)
        #expect(connection.remainingFrameByteCount == 900)
    }

    /// Frames left where they are until they're whole: every cut, with control frames between, in both roles. What's awaited is what's missing, no more and no less.
    @Test(arguments: [WebSocketRole.client, .server]) func `frames kept whole`(role: WebSocketRole) throws {
        let mask = role == .server ? testKey : nil
        let big = [UInt8](repeating: 0x62, count: 200), bigger = [UInt8](repeating: 0x63, count: 66_000)
        let frames = [
            frame(0x81, Self.hello, mask: mask), frame(0x89, [1, 2, 3], mask: mask), frame(0x82, big, mask: mask), frame(0x82, big, mask: mask), frame(0x01, [0xC3], mask: mask), frame(0x8A, [], mask: mask),
            frame(0x80, [0xA9], mask: mask), frame(0x82, bigger, mask: mask), frame(0x82, [], mask: mask), frame(0x88, close(1000, "bye"), mask: mask),
        ]
        let input = Array(frames.joined())
        let expected: [Received.Item] = [
            .message(.text, Self.hello, isCompressed: false), .ping([1, 2, 3]), .message(.binary, big, isCompressed: false), .message(.binary, big, isCompressed: false), .message(.text, [0xC3, 0xA9], isCompressed: false), .message(.binary, bigger, isCompressed: false), .message(.binary, [], isCompressed: false),
            .close(1000, Array("bye".utf8)),
        ]
        var options = WebSocketOptions()
        options.keepsFramesWhole = true
        /// The items, given `counts` bytes to start with and then `step` more each time, or what's awaited; and the parts messages came in.
        func run(first: Int, step: Int?) throws -> (items: [Received.Item], parts: Int) {
            var connection = WebSocketConnection(role: role, options: options), items: [Received.Item] = [], parts = 0, message: [UInt8] = []
            var start = 0, end = first
            while start < input.count {
                var piece = Array(input[start..<end])
                let count = piece.count
                var left = count, ends = false
                func take(_ event: borrowing WebSocketEvent, _ connection: borrowing WebSocketConnection) {
                    switch event {
                    case let .message(part):
                        parts += 1
                        message += [UInt8](copying: part.bytes)
                        if part.isLast { items.append(.message(part.kind, message, isCompressed: false)); message = [] }
                    case .ping: items.append(.ping([UInt8](copying: connection.controlPayload)))
                    case .pong: break
                    case let .close(code): items.append(.close(code?.rawValue, [UInt8](copying: connection.controlPayload)))
                    case .needsMore: ends = true
                    }
                }
                if role == .client {
                    var bytes = piece.span.bytes
                    while !ends { try take(connection.next(in: &bytes), connection); left = bytes.byteCount; if left == 0 { break } }
                } else {
                    var span = piece.mutableSpan
                    var bytes = span.mutableBytes
                    while !ends { try take(connection.next(in: &bytes), connection); left = bytes.byteCount; if left == 0 { break } }
                }
                // Nothing at hand, nothing awaited: whoever waits for more would wait for ever.
                let awaited = connection.awaitedByteCount
                #expect(left == 0 ? awaited == 0 : awaited > left, "\(left) left, \(awaited) awaited")
                start += count - left
                end = min(input.count, step.map { end + $0 } ?? max(start + awaited, end + 1))
                guard end > start || start == input.count else { throw WebSocketError.reservedBits }
            }
            return (items, parts)
        }
        let edges = Array(1...600) + Array(stride(from: 601, to: input.count, by: 997)) + Array(input.count - 20...input.count)
        for cut in edges {
            let result = try run(first: cut, step: nil)
            if result.items != expected || result.parts != 7 { Issue.record("cut at \(cut): \(result.parts) parts") }
        }
        for step in [1, 7, 4_096] where step > 1 || role == .client {
            let result = try run(first: step, step: step)
            #expect(result.items == expected && result.parts == 7)
        }
    }

    /// No bytes at all: the longest header is awaited where frames are kept whole, whether or not a message came before, and nothing changes; after a Close nothing is, and after
    /// an error it's thrown again.
    @Test(arguments: [WebSocketRole.client, .server], [false, true]) func `nothing left`(role: WebSocketRole, keepsFramesWhole: Bool) throws {
        let mask = role == .server ? testKey : nil
        var options = WebSocketOptions()
        options.keepsFramesWhole = keepsFramesWhole
        let awaited = keepsFramesWhole ? role == .server ? 14 : 10 : 0
        /// Whether the connection asks for more, having been given nothing (`receive` gives it nothing only after something).
        func needsMore(_ connection: inout WebSocketConnection) throws(WebSocketError) -> Bool {
            var none: [UInt8] = []
            if role == .client {
                var bytes = none.span.bytes
                if case .needsMore = try connection.next(in: &bytes) { return true }
            } else {
                var span = none.mutableSpan
                var bytes = span.mutableBytes
                if case .needsMore = try connection.next(in: &bytes) { return true }
            }
            return false
        }
        var connection = WebSocketConnection(role: role, options: options)
        for _ in 0..<2 {
            #expect(try needsMore(&connection))
            #expect(connection.awaitedByteCount == awaited)
            #expect(receive(frame(0x81, Self.hello, mask: mask), by: &connection).items == [.message(.text, Self.hello, isCompressed: false)])
            #expect(connection.awaitedByteCount == awaited)
        }
        #expect(receive(frame(0x88, [], mask: mask), by: &connection).items == [.close(nil, [])])
        #expect(try needsMore(&connection))
        #expect(connection.awaitedByteCount == 0)
        // Within a message in fragments.
        connection = WebSocketConnection(role: role, options: options)
        #expect(receive(frame(0x01, Self.hello, mask: mask), by: &connection).error == nil)
        #expect(try needsMore(&connection))
        #expect(connection.awaitedByteCount == awaited)
        #expect(receive(frame(0x83, [], mask: mask), by: &connection).error == .unknownOpcode)
        #expect(throws: WebSocketError.unknownOpcode) { try needsMore(&connection) }
    }

    /// What a frame that's kept whole can't be is said as soon as its header is there, not when it's all here.
    @Test(arguments: [WebSocketRole.client, .server]) func `kept whole within limits`(role: WebSocketRole) {
        let mask = role == .server ? testKey : nil
        var options = WebSocketOptions()
        options.keepsFramesWhole = true
        options.maximumMessageByteCount = 1_000
        for (bytes, error) in [
            (frame(0x82, [UInt8](repeating: 0, count: 1_001), mask: mask), WebSocketError.messageTooBig), (frame(0xB2, [UInt8](repeating: 0, count: 500), mask: mask), .reservedBits),
            (frame(0x89, [UInt8](repeating: 0, count: 126), mask: mask), .invalidControlFrame),
            (frame(0x83, [UInt8](repeating: 0, count: 500), mask: mask), .unknownOpcode), (frame(0x80, [UInt8](repeating: 0, count: 500), mask: mask), .unexpectedContinuation),
            (frame(0x82, [UInt8](repeating: 0, count: 100), mask: mask, lengthBytes: 2), .invalidLength),
        ] {
            // The header, and one byte.
            var connection = WebSocketConnection(role: role, options: options)
            #expect(receive(Array(bytes.prefix(role == .server ? 9 : 5)), by: &connection).error == error)
        }
    }
}
