import Darwin
import SwurlCore

/// What goes to standard error, or wherever `--stderr` says.
struct Messages {
    var descriptor = STDERR_FILENO
    var isSilent = false
    /// `-S`: errors are shown though `isSilent`.
    var showsErrors = false
    /// `-v`, `--trace`, `--trace-ascii`.
    var isVerbose = false
    var trace: Trace?

    /// `swurl: (7) Failed to…`
    func error(_ code: Int32, _ message: String) {
        guard !isSilent || showsErrors else { return }
        print("swurl: (\(code)) \(message)\n")
    }

    /// A failed transfer, or a command line that can't be (no number then, and the way to the help). Said already if it says nothing.
    func show(_ failure: TransferError) {
        guard !failure.message.isEmpty else { return }
        if failure.code == .failedInitialization {
            error("\(failure.message)\nswurl: try 'swurl --help' for more information")
        } else {
            error(failure.code.rawValue, failure.message)
        }
    }

    /// `Note: …`: what curl says only with `-v`.
    func note(_ message: String) { if isVerbose { print("Note: \(message)\n") } }

    /// An error without a code.
    func error(_ message: String) {
        guard !isSilent || showsErrors else { return }
        print("swurl: \(message)\n")
    }

    /// `Warning: …`, wrapped at the terminal's width as curl does it (79 columns without one).
    func warning(_ message: String) {
        if !isSilent { printWrapped(message, prefix: "Warning: ", width: TerminalWidth.columns - 9) }
    }

    /// Something wrong with a file of options or a variable, wrapped where curl wraps it, whose name is a letter shorter; in a terminal, where there's room.
    func problem(_ message: String) {
        if !isSilent || showsErrors { printWrapped(message, prefix: "swurl: ", width: TerminalWidth.known.map { $0 - 7 } ?? 73) }
    }

    private func printWrapped(_ message: String, prefix: String, width: Int) {
        // (However narrow the terminal is.)
        let width = max(width, 12)
        // (In bytes, as curl counts them: what isn't ASCII makes a line shorter, never longer.)
        var rest = message.commandLineBytes[...], text: [UInt8] = []
        while !rest.isEmpty {
            text += prefix.utf8
            var end = rest.endIndex
            if rest.count > width {
                let limit = rest.startIndex + width
                end = rest[..<limit].lastIndex(of: 0x20).map { $0 + 1 } ?? limit
            }
            text += rest[..<end]
            text.append(0x0A)
            rest = rest[end...]
        }
        writeAll(descriptor, text)
    }

    func print(_ text: String) { writeAll(descriptor, text.commandLineBytes) }
}
