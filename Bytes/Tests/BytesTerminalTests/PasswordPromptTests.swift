#if canImport(Darwin)
import BytesCrypto
import BytesTerminal
import BytesTesting
import Darwin
import Testing

/// A terminal of the test's own, which isn't the one it runs at: who types is at one end, the prompt at the other.
private final class Terminal: @unchecked Sendable {
    // (`@unchecked`: the descriptors don't change.)
    let typist: Int32, screen: Int32

    init() throws {
        var typist: Int32 = -1, screen: Int32 = -1
        try #require(openpty(&typist, &screen, nil, nil, nil) == 0)
        (self.typist, self.screen) = (typist, screen)
    }

    deinit { for descriptor in [typist, screen] { close(descriptor) } }

    var flags: tcflag_t {
        var state = termios()
        tcgetattr(screen, &state)
        return state.c_lflag
    }

    func read(until end: String) -> String {
        var text: [UInt8] = [], byte: UInt8 = 0
        while !text.reversed().starts(with: end.utf8.reversed()), Darwin.read(typist, &byte, 1) == 1 { text.append(byte) }
        return String(decoding: text, as: UTF8.self)
    }

    /// Asks, types `keys` once the prompt is there, and returns the answer and everything shown.
    ///
    /// (Not before the prompt: what's typed until then is thrown away.)
    func ask(_ keys: [UInt8], isInterrupted: @escaping @Sendable () -> Bool = { false }) async -> (answer: PasswordPrompt.Answer, shown: String) {
        async let answer = PasswordPrompt.read("Password: ", on: screen, isInterrupted: isInterrupted)
        let prompt = read(until: ": ")
        #expect(flags & tcflag_t(ECHO | ICANON | ISIG) == 0)
        _ = keys.withUnsafeBytes { write(typist, $0.baseAddress, $0.count) }
        return await (answer, prompt + read(until: "\n"))
    }
}

fileprivate extension PasswordPrompt.Answer {
    /// The text, or which of the others it is.
    var described: String {
        switch self {
        case let .text(secret): secret.withBytes { bytes in "text " + String(decoding: (0..<bytes.byteCount).map { bytes.unsafeLoad(fromByteOffset: $0, as: UInt8.self) }, as: UTF8.self) }
        case .none: "none"
        case .interruptedByKey: "key"
        case .interrupted: "interrupted"
        }
    }
}

struct PasswordPromptTests {
    private static let answers: [(keys: String, answer: String)] = [
        ("secret\n", "text secret"), ("pässword\r", "text pässword"), ("\n", "text "), ("ab\u{7F}\u{8}\u{8}c\n", "text c"), ("wrong\u{15}right\n", "text right"), ("\u{4}", "none"),
        ("a\u{4}\n", "text a\u{4}"), ("\u{3}", "key"), ("abc\u{3}", "key"),
    ]

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: answers)
    func `lines are read as they're typed and edited, and not shown`(keys: String, expected: String) async throws {
        let terminal = try Terminal(), flags = terminal.flags
        let (answer, shown) = await terminal.ask(Array(keys.utf8))
        #expect(answer.described == expected && shown == "Password: \r\n" && terminal.flags == flags && flags & tcflag_t(ECHO) != 0)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func `the longest answer`() async throws {
        // (A terminal's queue holds 1,024 bytes: the rest is written as it's read.)
        let terminal = try Terminal()
        let (answer, _) = await terminal.ask([UInt8](repeating: 0x61, count: 1500) + [0x62, 0x0A])
        #expect(answer.described == "text " + String(repeating: "a", count: 1023))
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func `an interruption from elsewhere`() async throws {
        let terminal = try Terminal(), flags = terminal.flags
        let (answer, shown) = await terminal.ask(Array("abc".utf8)) { true }
        #expect(answer.described == "interrupted" && shown == "Password: \r\n" && terminal.flags == flags)
    }

    /// (Whoever typed closes the other end, as a window that's closed does.)
    @Test(.ownThreads(timeLimit: .minutes(1))) func `a terminal that goes away`() async throws {
        var typist: Int32 = -1, screen: Int32 = -1
        try #require(openpty(&typist, &screen, nil, nil, nil) == 0)
        let terminal = screen
        defer { close(terminal) }
        async let answer = PasswordPrompt.read("?", on: terminal) { false }
        var byte: UInt8 = 0
        #expect(read(typist, &byte, 1) == 1 && write(typist, "abc", 3) == 3)
        // Until it has read them.
        var left: Int32 = 1
        while left > 0 { _ = ioctl(terminal, 0x4004_667F, &left) }
        close(typist)
        #expect(await answer.described == "text abc")
    }

    @Test func `no terminal`() {
        var ends: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0)
        defer { for end in ends { close(end) } }
        #expect(PasswordPrompt.read("", on: ends[0]) { false }.described == "none" && PasswordPrompt.read("", on: -1) { false }.described == "none")
    }
}
#endif
