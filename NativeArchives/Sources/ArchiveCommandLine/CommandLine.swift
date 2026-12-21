#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
package import Bytes
package import Disk
import Dispatch
import Foundation
import Synchronization

// What unwrap and nunzip share: unbuffered output, prompts that Ctrl-C ends cleanly, Ctrl-C cancelling the work
// (a second one exits at once), progress rows, and the notes for what a volume couldn't hold.

/// `write(2)`, under a name Console's own `write` members don't shadow.
private func systemWrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    // Unsafe: the caller's bytes. Safe: the caller passes a valid range.
    unsafe write(descriptor, bytes, count)
}

/// Unbuffered output, so prompts and progress interleave correctly with input and binary output.
///
/// Writes go through `write(2)` from the bytes, looping on short writes and `EINTR`. The first write to standard
/// output that fails (`EPIPE` once a reader such as `head` exits, when `SIGPIPE` is ignored) closes standard output for
/// the process: later writes are dropped, the failure is kept (``outputFailure``), and the handler given to
/// ``onOutputFailure(_:)`` runs once (unwrap's cancels the work). Without a handler (nunzip) the writes are dropped, as
/// before.
package enum Console {
    /// The `errno` of the write that closed standard output, or 0 while it's open.
    private static let failure = Atomic<Int32>(0)
    private static let failureHandler = Mutex<(@Sendable () -> Void)?>(nil)

    /// A line on standard output, above any progress rows (``ProgressBoard``).
    package static func out(_ line: String, terminator: String = "\n") {
        let text = line + terminator
        write(output: text.utf8.span.bytes)
    }

    /// Bytes on standard output, as given.
    package static func out(bytes: RawSpan) {
        write(output: bytes)
    }

    /// A line on standard error, above any progress rows (``ProgressBoard``). Its failures are dropped (there's
    /// nowhere to say so).
    package static func error(_ line: String, terminator: String = "\n") {
        let text = line + terminator
        ProgressBoard.note(text)
    }

    /// Runs `handler` once, when a write to standard output first fails (from whichever thread wrote).
    package static func onOutputFailure(_ handler: @escaping @Sendable () -> Void) {
        failureHandler.withLock { $0 = handler }
    }

    /// The `errno` of the write that closed standard output (`EPIPE`: its reader went away), or `nil` while it's open.
    package static var outputFailure: Int32? {
        let errorNumber = failure.load(ordering: .relaxed)
        return errorNumber == 0 ? nil : errorNumber
    }

    /// Whether standard output's reader went away (`EPIPE`): the tool then ends quietly.
    package static var outputClosedByReader: Bool { outputFailure == EPIPE }

    /// Lines ``Lines`` was given after standard output closed: how far a walk went on into a closed pipe (tests check
    /// that it stopped).
    package static let droppedLineCount = Atomic<Int>(0)

    private static func write(output bytes: RawSpan) {
        guard failure.load(ordering: .relaxed) == 0 else { return }
        let errorNumber = ProgressBoard.writingOutput { writeAll(STDOUT_FILENO, bytes) }
        guard errorNumber != 0 else { return }
        // The first failure only: one handler call, however many threads saw it.
        guard failure.compareExchange(expected: 0, desired: errorNumber, ordering: .relaxed).exchanged else { return }
        failureHandler.withLock { $0 }?()
    }

    /// Writes all of `bytes` to `descriptor`, looping on short writes, `EINTR`, and `EAGAIN` (a non-blocking descriptor
    /// waits until it's writable).
    ///
    /// - Returns: 0, or the `errno` of the write that failed.
    package static func writeAll(_ descriptor: Int32, _ bytes: RawSpan) -> Int32 {
        var offset = 0
        while offset < bytes.byteCount {
            // Unsafe: `write` reads the bytes past `offset`. Safe: `offset < byteCount`, within the span's memory, which
            // the closure borrows for the call.
            let written = bytes.withUnsafeBytes { buffer in
                unsafe systemWrite(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            let errorNumber = written < 0 ? errno : EIO
            switch errorNumber {
            case EINTR: continue
            case EAGAIN:
                var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                // Unsafe: `poll` reads and writes one local. Safe: valid for the call.
                _ = unsafe poll(&request, 1, -1)
            default: return errorNumber
            }
        }
        return 0
    }

    /// Lines on standard output gathered into writes of about `capacity` bytes, for output of many lines (a listing:
    /// one write per line was 167,541 `write` calls, and as many `Data`s, for Xcode's `.aea`). Written when full, and
    /// by ``flush()``, which the owner calls however its work ends (a `defer`); interleaving with ``out(_:terminator:)``
    /// is the owner's to avoid until then.
    package final class Lines {
        private var bytes: [UInt8] = []
        private let capacity: Int

        package init(capacity: Int = 64 << 10) {
            self.capacity = capacity
            bytes.reserveCapacity(capacity + 4_096)
        }

        package func append(_ line: String) {
            // Nothing more reaches a closed standard output (counted: how far a walk went on after it closed).
            guard Console.outputFailure == nil else {
                Console.droppedLineCount.add(1, ordering: .relaxed)
                return
            }
            bytes.append(contentsOf: line.utf8)
            bytes.append(0x0A)
            if bytes.count >= capacity { flush() }
        }

        /// Writes what's gathered (above any progress rows).
        package func flush() {
            guard !bytes.isEmpty else { return }
            Console.out(bytes: bytes.span.bytes)
            bytes.removeAll(keepingCapacity: true)
        }
    }

    /// Reads a password from the terminal without echoing it; `nil` for no terminal, nothing entered, or Ctrl-C. Progress
    /// rows are erased and not drawn until the answer.
    ///
    /// `readpassphrase(prompt, …, RPP_REQUIRE_TTY)` done here (glibc has none, and on macOS its own `read` isn't
    /// interrupted by a Ctrl-C another thread takes): the prompt to `/dev/tty` and a line read from it with echo off, a
    /// byte at a time (not canonical, no signals from the terminal), so Ctrl-C arrives as a byte and restores the terminal
    /// first. Then, where interrupts cancel the work (``Interrupts/onInterrupt(_:)``: unwrap, whose other archives may be
    /// expanding meanwhile), it cancels the work as any first Ctrl-C does, so what they staged is removed; elsewhere it
    /// ends the process as `SIGINT` does (status 130). A Ctrl-C signal from elsewhere (`kill -INT`) is seen within
    /// 0.2 s and ends the prompt the same way. Backspace and Ctrl-U edit; Ctrl-D on an empty line, or no terminal, is
    /// `nil`. At most 1,023 bytes are kept, as `readpassphrase` into a 1,024-byte buffer.
    package static func readPassword(_ prompt: String) -> String? {
        ProgressLine.suspended { Interrupts.forPasswordPrompt { readTerminalPassword(prompt) } }
    }

    private static func readTerminalPassword(_ prompt: String) -> String? {
        // Unsafe: the path's C string to `open`. Safe: a literal's, valid for the call.
        let terminal = unsafe open("/dev/tty", O_RDWR | O_CLOEXEC | O_NOCTTY)
        guard terminal >= 0 else { return nil }
        defer { close(terminal) }
        var saved = termios()
        // Unsafe: `tcgetattr` fills a local. Safe: `saved` is valid for the call.
        guard unsafe tcgetattr(terminal, &saved) == 0 else { return nil }
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ECHO | ECHONL | ICANON | ISIG | IEXTEN)
        // Unsafe: the control characters' tuple as bytes. Safe: `VMIN` and `VTIME` index within it (`NCCS`).
        withUnsafeMutableBytes(of: &raw.c_cc) { characters in
            // A read returns a byte, or nothing after 0.2 s: the loop then looks for a Ctrl-C signal from elsewhere (`poll`
            // doesn't work on macOS's terminal devices: it says ready, and `read` blocks).
            unsafe characters[Int(VMIN)] = 0
            unsafe characters[Int(VTIME)] = 2
        }
        // Unsafe (the `tcsetattr` calls): read a local. Safe: valid for each call.
        guard unsafe tcsetattr(terminal, TCSAFLUSH, &raw) == 0 else { return nil }
        let restore = { _ = unsafe tcsetattr(terminal, TCSAFLUSH, &saved) }
        func say(_ text: String) {
            var bytes = Array(text.utf8)
            guard !bytes.isEmpty else { return }
            // Unsafe: the bytes to `write`. Safe: the array's own, non-empty, valid for the call.
            _ = bytes.withUnsafeMutableBytes { unsafe systemWrite(terminal, $0.baseAddress!, $0.count) }
        }
        say(prompt)
        var line: [UInt8] = []
        var byte: UInt8 = 0
        reading: while true {
            let asked = ContinuousClock.now
            // Unsafe: `read` one byte into a local. Safe: valid for the call.
            let count = unsafe read(terminal, &byte, 1)
            if count < 0, errno == EINTR { continue }
            if count == 0 {
                // Nothing at once: the terminal went away.
                if ContinuousClock.now - asked < .milliseconds(100) { break }
                // Nothing for 0.2 s. Interrupted by a signal rather than the keyboard: the work is being cancelled.
                guard Interrupts.wasInterrupted, Interrupts.isRouted else { continue }
                restore()
                say("\n")
                return nil
            }
            guard count == 1 else { break }
            switch byte {
            case 0x0A, 0x0D: break reading
            case 0x03: // Ctrl-C: the terminal back, then the work cancelled, or the signal's default (status 130).
                restore()
                say("\n")
                if Interrupts.isRouted {
                    Interrupts.interruptFromPrompt()
                    return nil
                }
                signal(SIGINT, SIG_DFL)
                raise(SIGINT)
            case 0x04 where line.isEmpty: // Ctrl-D: no answer.
                restore()
                say("\n")
                return nil
            case 0x08, 0x7F: if !line.isEmpty { line.removeLast() }
            case 0x15: line.removeAll() // Ctrl-U
            default: if line.count < 1_023 { line.append(byte) }
            }
        }
        restore()
        say("\n")
        return String(decoding: line, as: UTF8.self)
    }

    /// Reads a line of input (a prompt's answer), Ctrl-C ending the process as at a password prompt; progress rows
    /// wait as for a password.
    package static func readLine() -> String? {
        ProgressLine.suspended { Interrupts.withDefaultHandling { Swift.readLine() } }
    }
}

/// Ctrl-C (and `SIGTERM`): the first cancels the work (``onInterrupt(_:)``'s closure), which ends as a cancellation
/// (the file being written removed, as a failed one is); a second exits at once (status 130), leaving what's set aside
/// for a later sweep.
package enum Interrupts {
    private static let state = Mutex<(cancel: (@Sendable () -> Void)?, interrupts: Int, sources: [any DispatchSourceSignal])>((nil, 0, []))
    /// Whether an interrupt came (the tool then exits 130).
    private static let interrupted = Atomic<Bool>(false)

    /// Routes `SIGINT` and `SIGTERM` to `cancel` (cancelling the work's task) from now on.
    package static func onInterrupt(_ cancel: @escaping @Sendable () -> Void) {
        state.withLock { state in
            state.cancel = cancel
            guard state.sources.isEmpty else { return }
            for signalNumber in [SIGINT, SIGTERM] {
                signal(signalNumber, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
                // A source coalesces signals that come close together: `data` is how many this event stands for.
                source.setEventHandler { Self.received(Int(source.data)) }
                source.resume()
                state.sources.append(source)
            }
        }
    }

    /// Whether interrupts cancel the work (``onInterrupt(_:)`` was called).
    static var isRouted: Bool { state.withLock { !$0.sources.isEmpty } }

    /// Ctrl-C read by a prompt itself (Linux's terminal password reading), as the signal would be.
    static func interruptFromPrompt() {
        received(1)
    }

    /// Runs a password prompt: as it is where interrupts cancel the work (`readpassphrase`'s own handler passes the signal
    /// on to the dispatch sources, which see it though it's ignored), else with the default handling.
    static func forPasswordPrompt<R>(_ body: () -> R) -> R {
        isRouted ? body() : withDefaultHandling(body)
    }

    private static func received(_ signals: Int) {
        interrupted.store(true, ordering: .relaxed)
        let (cancel, count) = state.withLock { state in
            state.interrupts += max(1, signals)
            return (state.cancel, state.interrupts)
        }
        if count > 1 {
            ProgressBoard.abandon()
            _exit(130)
        }
        cancel?()
    }

    /// Whether an interrupt cancelled the work.
    package static var wasInterrupted: Bool { interrupted.load(ordering: .relaxed) }

    /// Cancels the work as an interrupt would, without counting as one (standard output closed: the tool ends quietly,
    /// and its status isn't 130).
    package static func cancelWork() {
        state.withLock { $0.cancel }?()
    }

    /// A tool's work: `work` in a task of its own at `.userInitiated` (the user waits for it, and its child tasks, the
    /// decoders and writers, inherit it: at the default priority, Xcode's `.aea` expanded 0.3 s slower, Unwrap's
    /// RESULTS.md, 2026-12-11), interrupts cancelling it (``onInterrupt(_:)``), then `cleanup` (which may ask
    /// ``wasInterrupted``).
    ///
    /// - Parameters:
    ///   - work: The work; returns the exit status.
    ///   - cleanup: What runs after the work, interrupted or not.
    /// - Returns: The exit status: 130 after an interrupt, `work`'s otherwise.
    package static func run(_ work: sending @escaping @concurrent () async -> Int32, then cleanup: () async -> Void = {}) async -> Int32 {
        let task = Task(priority: .userInitiated, operation: work)
        onInterrupt { task.cancel() }
        let status = await task.value
        await cleanup()
        return wasInterrupted ? 130 : status
    }

    /// Runs `body` with the default handling of `SIGINT` and `SIGTERM` (a prompt reading the terminal: the signal ends
    /// the process after the reading function restores the terminal), then routes them back to cancelling.
    static func withDefaultHandling<R>(_ body: () -> R) -> R {
        let routed = state.withLock { !$0.sources.isEmpty }
        if routed {
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }
        defer {
            if routed {
                signal(SIGINT, SIG_IGN)
                signal(SIGTERM, SIG_IGN)
            }
        }
        return body()
    }
}

/// Rows of progress at the bottom of standard error, redrawn four times a second (polled, as the app's progress window
/// polls its expansions): one row per archive, stacked as the app stacks them, each its own lines. Other output goes
/// above them: every write through ``Console`` erases the rows, writes, and draws them again, so notes scroll up while
/// the rows stay at the bottom.
///
/// Rows render their own lines (``add(_:)``'s closure, called on the board's ticks only, outside its lock: a row can
/// sample a rate per tick). Lines are cut to the terminal's width, so none wraps (the cursor is moved back up by
/// lines); when the rows don't fit its height, those that do are drawn and a last line counts the rest. Nothing is
/// drawn while a prompt is under way (``suspended(_:)``).
package enum ProgressBoard {
    /// How often rows are redrawn: the app's poll interval (`Archiver.pollInterval`), which its rates are sampled at.
    package static let interval = Duration.milliseconds(250)

    /// A row's lines for a terminal `columns` wide.
    package typealias Render = @Sendable (_ columns: Int) -> [String]

    private struct Row {
        let id: Int
        let render: Render
        var lines: [String] = []
    }

    private struct State {
        var rows: [Row] = []
        var nextID = 0
        /// Lines on screen now (0: nothing drawn); the cursor is at the end of the last.
        var drawn = 0
        var prompts = 0
        /// Notes written during a prompt, written when it ends (not onto the prompt's line).
        var held = ""
        var ticker: Task<Void, Never>?
    }

    private static let state = Mutex(State())
    /// Whether standard output is the terminal the rows are drawn on: only then does writing it disturb them.
    private static let outputIsTerminal = isatty(STDOUT_FILENO) != 0
    /// Whether standard error is a terminal: rows are drawn only there (`--progress` into a file gets the notes alone).
    private static let errorIsTerminal = isatty(STDERR_FILENO) != 0

    /// Whether rows can be drawn: standard error is a terminal that takes escape sequences (not `TERM=dumb`).
    package static var isAvailable: Bool {
        guard isatty(STDERR_FILENO) != 0 else { return false }
        // Unsafe: `getenv`'s C string. Safe: read at once, before anything could change the environment.
        guard let term = unsafe getenv("TERM").map({ unsafe String(cString: $0) }) else { return false }
        return !term.isEmpty && term != "dumb"
    }

    /// Adds a row (drawn at the next tick) and returns its identifier for ``remove(_:)``.
    package static func add(_ render: @escaping Render) -> Int {
        state.withLock { state in
            let id = state.nextID
            state.nextID += 1
            state.rows.append(Row(id: id, render: render))
            if state.ticker == nil { state.ticker = Task { await tick() } }
            return id
        }
    }

    /// Removes a row, first writing `lines` above the rest (what stays in the scrollback; none by default).
    package static func remove(_ id: Int, leaving lines: [String] = []) {
        let ticker: Task<Void, Never>? = state.withLock { state in
            var text = erasure(&state)
            for line in lines {
                text += line + "\n"
            }
            state.rows.removeAll { $0.id == id }
            text += drawing(&state)
            write(text)
            guard state.rows.isEmpty else { return nil }
            defer { state.ticker = nil }
            return state.ticker
        }
        ticker?.cancel()
    }

    /// Writes `text` to standard error above the rows; during a prompt, holds it until the prompt ends, so it doesn't land
    /// on the prompt's line (archives expanding together go on writing their notes while one asks for a password).
    static func note(_ text: String) {
        state.withLock { state in
            if state.prompts > 0 {
                state.held += text
                return
            }
            write(erasure(&state) + text + drawing(&state))
        }
    }

    /// Runs `write` (a write to standard output) with the rows erased first and drawn again after, when standard output is
    /// their terminal. `write`'s result is returned.
    static func writingOutput<R>(_ write: () -> R) -> R {
        if !outputIsTerminal { return write() }
        return state.withLock { state in
            guard state.drawn > 0 else { return write() }
            Self.write(erasure(&state))
            let result = write()
            Self.write(drawing(&state))
            return result
        }
    }

    /// Ends the rows' last line, for a process about to exit at once (a second Ctrl-C), so the shell's prompt starts on a
    /// line of its own. Skipped when another thread is drawing (exiting matters more than the line).
    static func abandon() {
        _ = state.withLockIfAvailable { state in
            if state.drawn > 0 { write("\n") }
        }
    }

    /// Runs `body` (a prompt and its answer) with the rows erased and not drawn until it returns.
    package static func suspended<R>(_ body: () -> R) -> R {
        state.withLock { state in
            state.prompts += 1
            write(erasure(&state))
        }
        defer {
            state.withLock { state in
                state.prompts -= 1
                guard state.prompts == 0 else { return }
                let held = state.held
                state.held = ""
                write(held + drawing(&state))
            }
        }
        return body()
    }

    /// Renders every row and draws them, each `interval`, until the last row is removed.
    private static func tick() async {
        while !Task.isCancelled {
            let columns = terminalSize().columns
            let rows = state.withLock { $0.rows.map { ($0.id, $0.render) } }
            // Outside the lock: rendering reads counters, samples rates, and formats numbers.
            let rendered = rows.map { ($0.0, $0.1(columns)) }
            state.withLock { state in
                for (id, lines) in rendered {
                    if let index = state.rows.firstIndex(where: { $0.id == id }) { state.rows[index].lines = lines }
                }
                write(erasure(&state) + drawing(&state))
            }
            try? await Task.sleep(for: interval)
        }
    }

    /// What erases the rows on screen (the cursor back to the first line's start, then everything below cleared).
    private static func erasure(_ state: inout State) -> String {
        defer { state.drawn = 0 }
        switch state.drawn {
        case 0: return ""
        case 1: return "\r\u{1B}[J"
        default: return "\r\u{1B}[\(state.drawn - 1)A\u{1B}[J"
        }
    }

    /// What draws the rows (after an erasure), as many as the terminal's height takes; nothing during a prompt.
    private static func drawing(_ state: inout State) -> String {
        guard state.prompts == 0, errorIsTerminal else { return "" }
        let size = terminalSize()
        // One line short of the height, so drawing never scrolls the first line off the screen.
        let room = max(1, size.rows - 1)
        var lines: [String] = []
        for (index, row) in state.rows.enumerated() where !row.lines.isEmpty {
            let left = state.rows.count - index
            if lines.count + row.lines.count > room - (left > 1 ? 1 : 0) {
                // A terminal too short for even one row: as much of it as fits.
                if lines.isEmpty { lines = Array(row.lines.prefix(room)) } else { lines.append("… and \(left) more") }
                break
            }
            lines += row.lines
        }
        guard !lines.isEmpty else { return "" }
        state.drawn = lines.count
        return lines.map { TerminalText.cut(TerminalText.safe($0), to: size.columns - 1) }.joined(separator: "\n")
    }

    private static func write(_ text: String) {
        guard !text.isEmpty else { return }
        _ = Console.writeAll(STDERR_FILENO, text.utf8.span.bytes)
    }

    /// Standard error's terminal's size (80 by 24 when it can't be read).
    private static func terminalSize() -> (columns: Int, rows: Int) {
        var size = winsize()
        // Unsafe: `ioctl` fills a local. Safe: `TIOCGWINSZ` writes one `winsize`, valid for the call.
        guard unsafe ioctl(STDERR_FILENO, UInt(TIOCGWINSZ), &size) == 0, size.ws_col > 0, size.ws_row > 0 else { return (80, 24) }
        return (Int(size.ws_col), Int(size.ws_row))
    }
}

/// Text measured and cut in a terminal's columns, and made safe to draw.
package enum TerminalText {
    /// The columns `character` takes: 0 for control characters (``safe(_:)`` replaces them first), combining marks, and
    /// format characters alone; 2 for a character shown as emoji (emoji presentation, a variation selector 16, or a ZWJ
    /// sequence: one glyph) or in an East Asian wide range; else 1. (An approximation of `wcwidth` in a UTF-8 locale,
    /// which this process can't count on: enough that a row never wraps. East Asian ambiguous characters count 1, as
    /// terminals show them by default.)
    static func columns(of character: Character) -> Int {
        let scalars = character.unicodeScalars
        var width = 0
        for scalar in scalars {
            let properties = scalar.properties
            if scalar.value == 0xFE0F || properties.isEmojiPresentation { return 2 }
            switch properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .format, .control: continue
            default: break
            }
            switch scalar.value {
            case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
                 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
                width = max(width, 2)
            default:
                width = max(width, 1)
            }
        }
        return width
    }

    /// The columns `text` takes.
    package static func columns(of text: some StringProtocol) -> Int {
        text.reduce(0) { $0 + columns(of: $1) }
    }

    /// `text` with control characters (C0, DEL, C1: a newline or an escape sequence in an archive's name) shown as `?`,
    /// so drawing it moves the cursor only as counted and sends the terminal nothing to interpret.
    package static func safe(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isControl) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            result.append(isControl(scalar) ? "?" : scalar)
        }
        return String(result)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }

    /// `text` cut to `width` columns, ending in `…` when cut.
    package static func cut(_ text: String, to width: Int) -> String {
        guard columns(of: text) > width else { return text }
        guard width > 1 else { return width == 1 ? "…" : "" }
        var used = 0
        var end = text.startIndex
        for character in text {
            let taken = columns(of: character)
            if used + taken > width - 1 { break }
            used += taken
            end = text.index(after: end)
        }
        return text[..<end] + "…"
    }

    /// `text` cut in the middle to `width` columns (`Very…Name.aea`), as the app truncates a row's name: characters
    /// taken from each end in turn (the end first: an extension tells archives apart) while they fit.
    package static func cutInMiddle(_ text: String, to width: Int) -> String {
        guard columns(of: text) > width else { return text }
        guard width > 2 else { return cut(text, to: width) }
        let characters = Array(text)
        var head = 0, tail = characters.count, used = 1
        var fromEnd = true
        var stuck = 0
        while head < tail, stuck < 2 {
            let taken = columns(of: fromEnd ? characters[tail - 1] : characters[head])
            if used + taken <= width {
                used += taken
                if fromEnd { tail -= 1 } else { head += 1 }
                stuck = 0
            } else {
                // That side's next doesn't fit: the other side may still have a narrower one.
                stuck += 1
            }
            fromEnd.toggle()
        }
        return String(characters[..<head]) + "…" + String(characters[tail...])
    }
}

/// One extraction's row on the board as a single line (nunzip's, and any caller of ``show(_:)``): the percent done,
/// entries, and MiB, then the rate.
package enum ProgressLine {
    /// Runs `body` (a prompt and its answer) with progress erased and not drawn (``ProgressBoard/suspended(_:)``).
    package static func suspended<R>(_ body: () -> R) -> R {
        ProgressBoard.suspended(body)
    }

    /// Runs `body` with `progress` drawn (when `shown`), then sets it `done` and ends the line, whether `body` returned
    /// or threw, so what's printed next starts on a line of its own.
    package static func around<R, E: Error>(
        _ progress: ExtractionProgress, shown: Bool, _ body: () async throws(E) -> R
    ) async throws(E) -> R {
        guard shown else { return try await body() }
        let line = show(progress)
        let result: Result<R, E>
        do throws(E) {
            result = try await .success(body())
        } catch {
            result = .failure(error)
        }
        await end(line, progress)
        return try result.get()
    }

    /// Sets `progress` `done` and waits for `line` (from ``show(_:)``, or `nil` when not shown) to end.
    package static func end(_ line: Task<Void, Never>?, _ progress: ExtractionProgress) async {
        progress.setStage(.done)
        await line?.value
    }

    /// Draws `progress` until its stage is `done` or the returned task is cancelled; leaves its last reading in the
    /// scrollback (or nothing, when nothing was counted: an archive that failed to open).
    package static func show(_ progress: ExtractionProgress) -> Task<Void, Never> {
        let samples = Mutex<[Int]>([])
        let row = ProgressBoard.add { _ in
            let reading = progress.read()
            let rate = samples.withLock { samples in
                samples = ExtractionProgress.Rate.recording(reading.bytes, in: samples)
                return ExtractionProgress.Rate.bytesPerSecond(samples: samples, interval: ProgressBoard.interval)
            }
            return [text(reading, rate: rate)]
        }
        return Task {
            for await reading in progress.readings(every: ProgressBoard.interval) where reading.stage == .done {
                break
            }
            let last = progress.read()
            ProgressBoard.remove(row, leaving: last.entries == 0 && last.expectedEntries == 0 ? [] : [text(last, rate: nil)])
        }
    }

    private static func text(_ reading: ExtractionProgress.Reading, rate: Double?) -> String {
        // Before the totals are known there's nothing to count against.
        guard reading.stage != .preparing else { return "preparing" }
        let percent = reading.fraction.map { fraction in
            let tenths = Int(fraction * 1_000)
            return "\(tenths / 10).\(tenths % 10)%"
        } ?? "?"
        let stage = switch reading.stage {
        case .finishing: "  finishing"
        case .publishing: "  publishing"
        case .discarding: "  stopping"
        default: ""
        }
        let speed = rate.map { "  \(Int($0) >> 20) MiB/s" } ?? ""
        return "\(percent)  \(reading.entries) of \(reading.expectedEntries) entries, \(reading.bytes >> 20) of \(reading.expectedBytes >> 20) MiB\(speed)\(stage)"
    }
}

package enum ShortfallNotes {
    /// One line on standard error for each thing the volume couldn't hold (hard links made as copies on exFAT, items
    /// unquarantined, …): none is a failure, so the exit status doesn't change.
    package static func print(_ shortfalls: VolumeShortfalls, tool: String) {
        for note in shortfalls.notes {
            Console.error("\(tool): \(note)")
        }
    }
}

/// Times as Info-ZIP's listings show them, `MM-dd-yyyy HH:mm` in local time: the zone's offset (Disk's
/// `TimeZoneRules.current`, read once a listing) and Bytes' civil dates, without Foundation. The text
/// `Date.VerbatimFormatStyle` gave in a Gregorian calendar.
package enum ListingTime {
    /// `time` in `zone`, as `MM-dd-yyyy HH:mm` (the proleptic Gregorian calendar; a year past 9999 in full).
    ///
    /// - Parameters:
    ///   - time: The instant.
    ///   - zone: The time zone to show it in.
    /// - Returns: The text, 16 characters for years 0 through 9999.
    package static func text(_ time: Timestamp, in zone: TimeZoneRules) -> String {
        let local = time.seconds.addingSaturating(Int64(zone.offset(atSecondsSince1970: time.seconds)))
        let (days, second) = UTCDateTime.daysAndSecond(secondsSince1970: local)
        let (year, month, day) = UTCDateTime.civilDate(daysSince1970: days)
        func padded(_ value: some BinaryInteger, to width: Int) -> String {
            let digits = String(value.magnitude)
            let text = String(repeating: "0", count: max(0, width - digits.count)) + digits
            return value < 0 ? "-" + text : text
        }
        return "\(padded(month, to: 2))-\(padded(day, to: 2))-\(padded(year, to: 4)) \(padded(second / 3_600, to: 2)):\(padded(second / 60 % 60, to: 2))"
    }
}
