internal import Bytes
internal import BytesJSON
internal import BytesSockets
internal import Darwin
internal import FileBytes
internal import SwerfCore

/// Where reports go: lines, gathered, and written with one call for each event.
package final class Output {
    private let descriptor: Int32, errorDescriptor: Int32
    private var lines: [UInt8] = []
    /// What goes before every line of a report.
    private let timestampFormat: String?
    var title: String?
    /// What a server sends to a client that wants it (`--get-server-output`): every line since this was last emptied, once it's asked for.
    var kept: String?
    /// Whether a signal has ended the program, for what's still to be written. (Each watch hears of every signal: this one's are never taken back.)
    private let signals: SignalWatch
    /// Once a signal has come: until when whoever reads may take nothing.
    private var patience: UInt64?

    /// How long that is: somebody who reads has long read by then.
    private static let patienceNanoseconds: UInt64 = 1_000_000_000

    /// - Parameters:
    ///   - descriptor: Where results go: standard output, or a log file.
    ///   - errorDescriptor: Where errors go: standard error, or the log file.
    ///   - signals: Those that end the program: after one, what nobody reads isn't waited for.
    package init(_ descriptor: Int32, errors errorDescriptor: Int32, timestampFormat: String?, endingWith signals: [Int32] = []) {
        self.signals = SignalWatch(signals)
        self.descriptor = descriptor
        self.errorDescriptor = errorDescriptor
        self.timestampFormat = timestampFormat
        lines.reserveCapacity(4096)
        if !signals.isEmpty { Self.catchTimer() }
    }

    private var timestamp: String { timestampFormat.map { Numbers.time(Int(Timestamp.now.seconds), $0, isUTC: false) } ?? "" }

    /// A line of a report.
    func report(_ text: String) {
        let line = timestamp + (title.map { "\($0):  " } ?? "") + text + "\n"
        lines += line.utf8
        kept? += line
    }

    /// Text as it is, between the reports: `--debug`'s, JSON.
    func write(_ text: String) {
        lines += text.utf8
        lines.append(0x0A)
    }

    func write(_ value: JSONValue, _ style: JSONValue.Style) {
        lines.append(value, style: style)
        lines.append(0x0A)
    }

    package func error(_ text: String) {
        flush()
        put("\(timestamp)swerf: \(text)\n", errorDescriptor)
    }

    package func warning(_ text: String) {
        flush()
        put("warning: \(text)\n", STDERR_FILENO)
    }

    package func flush() {
        guard !lines.isEmpty else { return }
        // (Nobody is left to tell that a result can't be written.)
        write(lines.span.bytes, to: descriptor)
        lines.removeAll(keepingCapacity: true)
    }

    private func put(_ text: String, _ descriptor: Int32) { write(text.utf8Span.span.bytes, to: descriptor) }

    /// Writes all of `bytes`, however long somebody takes to read them; but only until a signal ends the program, and nobody reads any more.
    ///
    /// A write to a pipe or a terminal can block for ever. (Asked with `poll`, a pipe has room when it hasn't enough, and the descriptor may be others' too, so that
    /// it can't be made one that doesn't block.) So while there's one, a timer interrupts it again and again: a signal that has come by then is seen, whenever it did.
    private func write(_ bytes: RawSpan, to descriptor: Int32) {
        var status = stat()
        // Unsafe: `fstat` fills the structure. Safe: it's the type it takes.
        let isFile = unsafe fstat(descriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFREG
        guard !isFile, signals.descriptor >= 0 else {
            _ = FileIO.writeAll(descriptor, bytes)
            return
        }
        Self.setTimer(100_000)
        defer { Self.setTimer(0) }
        var written = 0
        while written < bytes.byteCount {
            // Unsafe: `write` reads the bytes past `written`. Safe: they're within the span, valid for the call.
            let count = bytes.withUnsafeBytes { unsafe Darwin.write(descriptor, $0.baseAddress! + written, $0.count - written) }
            if count > 0 {
                written += count
                if patience != nil { patience = now() &+ Self.patienceNanoseconds }
                continue
            }
            guard count < 0, errno == EINTR || errno == EAGAIN else { return }
            // (Somebody else has made it one that doesn't block.)
            if errno == EAGAIN { usleep(10000) }
            if let patience { if now() >= patience { return } } else if hasSignal { patience = now() &+ Self.patienceNanoseconds }
        }
    }

    private var hasSignal: Bool { waitUntilReady(signals.descriptor, for: Int16(POLLIN), Deadline(time: 0)) != 0 }

    /// Sends the process `SIGALRM` every so many microseconds; 0 for no more.
    private static func setTimer(_ microseconds: Int32) {
        let time = timeval(tv_sec: 0, tv_usec: microseconds)
        var timer = itimerval(it_interval: time, it_value: time)
        // Unsafe: `setitimer` reads the structure. Safe: it's the type it takes.
        _ = unsafe setitimer(ITIMER_REAL, &timer, nil)
    }

    /// Has `SIGALRM`, which nothing else here uses, do no more than end calls that block.
    private static func catchTimer() {
        // (Without `SA_RESTART`.) Unsafe: a structure with a function. Safe: the function does nothing, which any thread can do at any time.
        var action = sigaction()
        unsafe action.__sigaction_u.__sa_handler = { _ in }
        _ = unsafe sigaction(SIGALRM, &action, nil)
    }
}
