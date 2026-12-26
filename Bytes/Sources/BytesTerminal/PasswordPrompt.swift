internal import Bytes
public import BytesCrypto
#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

/// Asks for a password at the terminal, whatever standard input and output are, without showing it.
///
/// Backspace and Ctrl-U edit it. At most 1,023 bytes are kept, as with `readpassphrase` and room for 1,024.
public enum PasswordPrompt {
    public enum Answer: Sendable {
        /// What was typed before Enter (nothing, for Enter alone), or before the terminal went away.
        case text(SecretBytes)
        /// There's no terminal, or Ctrl-D came in place of an answer.
        case none
        /// Ctrl-C. No signal comes of it: that's the caller's to raise, now that the terminal is as it was.
        case interruptedByKey
        /// `isInterrupted` said so.
        case interrupted
    }

    /// Shows `prompt` and reads a line. The terminal is as it was before when this returns, however it does.
    ///
    /// A signal whose own action ends the process ends it here too, and leaves a terminal that shows nothing of what's typed: catch those that may come (`SIGINT`,
    /// `SIGTERM`, `SIGHUP`), and answer through `isInterrupted`.
    ///
    /// - Parameter isInterrupted: Whether to give up, for a signal that came from elsewhere; asked every 0.2 seconds, and after a signal.
    public static func read(_ prompt: String, isInterrupted: () -> Bool) -> Answer {
        // Unsafe: the path's C string to `open`. Safe: a literal's, valid for the call.
        let terminal = unsafe open("/dev/tty", O_RDWR | O_CLOEXEC | O_NOCTTY)
        guard terminal >= 0 else { return .none }
        defer { close(terminal) }
        return read(prompt, on: terminal, isInterrupted: isInterrupted)
    }

    /// The same at an open terminal, which stays open.
    package static func read(_ prompt: String, on terminal: Int32, isInterrupted: () -> Bool) -> Answer {
        var saved = termios()
        // Unsafe: `tcgetattr` fills a local. Safe: `saved` is valid for the call.
        guard unsafe tcgetattr(terminal, &saved) == 0 else { return .none }
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ECHO | ECHONL | ICANON | ISIG | IEXTEN)
        // Unsafe: the control characters' tuple as bytes. Safe: `VMIN` and `VTIME` index within it (`NCCS`).
        withUnsafeMutableBytes(of: &raw.c_cc) { characters in
            // A read returns a byte, or nothing after 0.2 s: the loop then asks for an interruption from elsewhere (`poll` doesn't work on
            // macOS's terminal devices: it says ready, and `read` blocks).
            unsafe characters[Int(VMIN)] = 0
            unsafe characters[Int(VTIME)] = 2
        }
        // Unsafe (all `tcsetattr` calls): read a local. Safe: valid for each call.
        while unsafe tcsetattr(terminal, TCSAFLUSH, &raw) != 0 {
            // It waits for what's still to be shown, for ever if that was stopped (Ctrl-S).
            guard errno == EINTR else { return .none }
            if isInterrupted() { return .interrupted }
        }
        defer {
            // The same wait; after a signal without it, so that the terminal is always as it was.
            if unsafe tcsetattr(terminal, TCSAFLUSH, &saved) != 0 { _ = unsafe tcsetattr(terminal, TCSANOW, &saved) }
            write("\n", to: terminal)
        }
        write(prompt, to: terminal)
        return readLine(on: terminal, isInterrupted)
    }

    private static func readLine(on terminal: Int32, _ isInterrupted: () -> Bool) -> Answer {
        // Room for the longest answer from the start: growing would leave what was typed in freed buffers. All of it is cleared at the end, what was
        // erased from it too.
        var line = [UInt8](repeating: 0, count: 1023), length = 0, byte: UInt8 = 0
        defer {
            secureZero(&line)
            secureZero(&byte)
        }
        while true {
            let asked = milliseconds()
            // Unsafe: `read` one byte into a local. Safe: valid for the call.
            let count = unsafe systemRead(terminal, &byte, 1)
            if count < 0, errno == EINTR {
                if isInterrupted() { return .interrupted }
                continue
            }
            if count == 0, milliseconds() - asked >= 100 {
                // Nothing for 0.2 s. (Nothing at once: the terminal went away.)
                if isInterrupted() { return .interrupted }
                continue
            }
            guard count == 1, byte != 0x0A, byte != 0x0D else { return .text(SecretBytes(copying: line.span.extracting(first: length).bytes)) }
            switch byte {
            case 0x03: return .interruptedByKey // Ctrl-C
            case 0x04 where length == 0: return .none // Ctrl-D
            case 0x08, 0x7F: length = max(length - 1, 0) // Backspace
            case 0x15: length = 0 // Ctrl-U
            default:
                if length < line.count {
                    line[length] = byte
                    length += 1
                }
            }
        }
    }

    private static func write(_ text: String, to terminal: Int32) {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return }
        // Unsafe: the bytes to `write`. Safe: the array's own, not empty, valid for the call.
        _ = bytes.withUnsafeBytes { unsafe systemWrite(terminal, $0.baseAddress!, $0.count) }
    }

    /// On a clock that nobody sets.
    private static func milliseconds() -> Int {
        var time = timespec()
        // Unsafe: C fills a local. Safe: valid for the call.
        _ = unsafe clock_gettime(CLOCK_MONOTONIC, &time)
        return Int(time.tv_sec) * 1000 + Int(time.tv_nsec) / 1_000_000
    }
}

// (By other names than this module's own functions.)

private func systemRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    // Unsafe: as the caller says.
    unsafe read(descriptor, buffer, count)
}

private func systemWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    // Unsafe: as the caller says.
    unsafe write(descriptor, buffer, count)
}
