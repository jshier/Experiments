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

    /// `Warning: …`, wrapped at the terminal's width as curl does it (79 columns).
    func warning(_ message: String) {
        if !isSilent { printWrapped(message, prefix: "Warning: ", width: 70) }
    }

    /// Something wrong with a file of options or a variable, wrapped where curl wraps it, whose name is a letter shorter.
    func problem(_ message: String) {
        if !isSilent || showsErrors { printWrapped(message, prefix: "swurl: ", width: 73) }
    }

    private func printWrapped(_ message: String, prefix: String, width: Int) {
        var rest = message[...]
        var text = ""
        while !rest.isEmpty {
            text += prefix
            if rest.utf8.count > width {
                let limit = rest.index(rest.startIndex, offsetBy: width)
                let cut = rest[..<limit].lastIndex(of: " ").map { rest.index(after: $0) } ?? limit
                text += rest[..<cut]
                rest = rest[cut...]
            } else {
                text += rest
                rest = ""
            }
            text += "\n"
        }
        print(text)
    }

    func print(_ text: String) { writeAll(descriptor, [UInt8](text.utf8)) }
}
