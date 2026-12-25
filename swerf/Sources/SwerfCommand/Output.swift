internal import BytesJSON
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

    /// - Parameters:
    ///   - descriptor: Where results go: standard output, or a log file.
    ///   - errorDescriptor: Where errors go: standard error, or the log file.
    package init(_ descriptor: Int32, errors errorDescriptor: Int32, timestampFormat: String?) {
        self.descriptor = descriptor
        self.errorDescriptor = errorDescriptor
        self.timestampFormat = timestampFormat
        lines.reserveCapacity(4096)
    }

    private var timestamp: String { timestampFormat.map { Numbers.time(time(nil), $0, isUTC: false) } ?? "" }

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
        _ = FileIO.writeAll(descriptor, lines.span.bytes)
        lines.removeAll(keepingCapacity: true)
    }

    private func put(_ text: String, _ descriptor: Int32) { _ = FileIO.writeAll(descriptor, text.utf8Span.span.bytes) }
}
