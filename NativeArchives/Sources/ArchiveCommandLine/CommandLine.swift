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
// (a second one exits at once), a progress line, and the notes for what a volume couldn't hold.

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

    /// A line on standard output. While a progress line shows, it's erased first (it's redrawn at its next reading).
    package static func out(_ line: String, terminator: String = "\n") {
        let text = ProgressLine.erasure + line + terminator
        write(output: text.utf8.span.bytes)
    }

    /// Bytes on standard output, as given.
    package static func out(bytes: RawSpan) {
        write(output: bytes)
    }

    /// A line on standard error, after erasing a progress line that shows.
    package static func error(_ line: String, terminator: String = "\n") {
        raw(ProgressLine.erasure + line + terminator)
    }

    /// Standard error as given: the progress line's own drawing. Its failures are dropped (there's nowhere to say so).
    static func raw(_ text: String) {
        _ = writeAll(STDERR_FILENO, text.utf8.span.bytes)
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
        let errorNumber = writeAll(STDOUT_FILENO, bytes)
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

        /// Writes what's gathered (erasing a progress line that shows first).
        package func flush() {
            guard !bytes.isEmpty else { return }
            let erasure = ProgressLine.erasure
            if !erasure.isEmpty { Console.write(output: erasure.utf8.span.bytes) }
            Console.out(bytes: bytes.span.bytes)
            bytes.removeAll(keepingCapacity: true)
        }
    }

    /// Reads a password from the terminal without echoing it. Ctrl-C at the prompt restores the terminal and ends the
    /// process (as the shell expects: status 130): `readpassphrase` handles the signal itself while it reads, so the
    /// interrupt handling is set aside meanwhile. A progress line is erased and not drawn until the answer.
    package static func readPassword(_ prompt: String) -> String? {
        ProgressLine.suspended { Interrupts.withDefaultHandling {
            #if !canImport(Darwin)
            return readTerminalPassword(prompt)
            #else
            var buffer = [CChar](repeating: 0, count: 1024)
            // Unsafe: readpassphrase(3) writes a NUL-terminated string into the buffer, within its count.
            let result = buffer.withUnsafeMutableBufferPointer { buffer in
                unsafe readpassphrase(prompt, buffer.baseAddress, buffer.count, RPP_REQUIRE_TTY)
            }
            guard unsafe result != nil else { return nil }
            // Unsafe: the buffer as a C string. Safe: `readpassphrase` NUL-terminated it within the buffer.
            return buffer.withUnsafeBufferPointer { unsafe String(cString: $0.baseAddress!) }
            #endif
        } }
    }

    #if !canImport(Darwin)
    /// Linux's `readpassphrase(prompt, …, RPP_REQUIRE_TTY)` (glibc has none): the prompt to `/dev/tty` and a line read
    /// from it with echo off, a byte at a time (not canonical, no signals from the terminal), so Ctrl-C restores the
    /// terminal first and then ends the process as `SIGINT` does. Backspace and Ctrl-U edit; Ctrl-D on an empty line,
    /// or no terminal, is `nil`. At most 1,023 bytes are kept, as `readpassphrase` into a 1,024-byte buffer.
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
            unsafe characters[Int(VMIN)] = 1
            unsafe characters[Int(VTIME)] = 0
        }
        // Unsafe (the `tcsetattr` calls): read a local. Safe: valid for each call.
        guard unsafe tcsetattr(terminal, TCSAFLUSH, &raw) == 0 else { return nil }
        let restore = { _ = unsafe tcsetattr(terminal, TCSAFLUSH, &saved) }
        func say(_ text: String) {
            var bytes = Array(text.utf8)
            // Unsafe: the bytes to `write`. Safe: the array's own, valid for the call.
            _ = bytes.withUnsafeMutableBytes { unsafe write(terminal, $0.baseAddress, $0.count) }
        }
        say(prompt)
        var line: [UInt8] = []
        var byte: UInt8 = 0
        // Unsafe: `read` one byte into a local. Safe: valid for the call.
        reading: while unsafe read(terminal, &byte, 1) == 1 {
            switch byte {
            case 0x0A, 0x0D: break reading
            case 0x03: // Ctrl-C: the terminal back, then the signal's default (the process ends, status 130).
                restore()
                say("\n")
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
    #endif

    /// Reads a line of input (a prompt's answer), Ctrl-C ending the process as at a password prompt; a progress line
    /// waits as for a password.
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

    private static func received(_ signals: Int) {
        interrupted.store(true, ordering: .relaxed)
        let (cancel, count) = state.withLock { state in
            state.interrupts += max(1, signals)
            return (state.cancel, state.interrupts)
        }
        if count > 1 { _exit(130) }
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

/// A progress line on standard error, redrawn twice a second from an extraction's counters (polled, as the app's
/// window polls them): the percent done, entries, and MiB, then the rate.
package enum ProgressLine {
    /// Lines showing, and prompts under way (a line isn't drawn during one).
    private static let showing = Atomic<Int>(0)
    private static let prompts = Atomic<Int>(0)

    /// What erases a showing line before other output: a carriage return and an erase to the line's end, or nothing.
    static var erasure: String {
        showing.load(ordering: .relaxed) > 0 ? "\r\u{1B}[K" : ""
    }

    /// Runs `body` (a prompt and its answer) with progress lines erased and not drawn.
    package static func suspended<R>(_ body: () -> R) -> R {
        prompts.add(1, ordering: .relaxed)
        defer { prompts.subtract(1, ordering: .relaxed) }
        Console.raw(erasure)
        return body()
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

    /// Draws `progress` until its stage is `done` or the returned task is cancelled; ends the line (or erases it, when
    /// nothing was counted: an archive that failed to open).
    package static func show(_ progress: ExtractionProgress) -> Task<Void, Never> {
        showing.add(1, ordering: .relaxed)
        return Task {
            var samples: [Int] = []
            let interval = Duration.milliseconds(500)
            for await reading in progress.readings(every: interval) {
                // The last reading (`done`) is drawn once, below.
                if reading.stage == .done { break }
                samples = ExtractionProgress.Rate.recording(reading.bytes, in: samples)
                if prompts.load(ordering: .relaxed) > 0 { continue }
                draw(reading, rate: ExtractionProgress.Rate.bytesPerSecond(samples: samples, interval: interval), end: "")
            }
            let last = progress.read()
            if last.entries == 0, last.expectedEntries == 0 {
                Console.raw("\r\u{1B}[K")
            } else {
                draw(last, rate: nil, end: "\n")
            }
            showing.subtract(1, ordering: .relaxed)
        }
    }

    private static func draw(_ reading: ExtractionProgress.Reading, rate: Double?, end: String) {
        // Before the totals are known there's nothing to count against.
        guard reading.stage != .preparing else {
            Console.raw("\rpreparing\u{1B}[K" + end)
            return
        }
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
        Console.raw(
            "\r\(percent)  \(reading.entries) of \(reading.expectedEntries) entries, \(reading.bytes >> 20) of \(reading.expectedBytes >> 20) MiB\(speed)\(stage)\u{1B}[K" + end
        )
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
