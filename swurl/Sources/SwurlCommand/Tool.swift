import ArgumentParser
import Darwin
import HTTPBytes
import SwurlCore

/// The program: a command line in, an exit code out.
public enum SwurlTool {
    static let version = "0.1.0"

    /// The options as the parser describes them, in JSON: what `Arguments`' tables are checked against.
    package static var optionsDescription: String { Swurl._dumpHelp() }

    /// Runs the command line and ends the process.
    public static func main() -> Never {
        // A closed pipe is an error to report (23), not the end.
        signal(SIGPIPE, SIG_IGN)
        // Nothing here waits to be flushed or closed (output is written as it comes), so the process ends at once.
        _exit(run())
    }

    static func run() -> Int32 {
        let options: Swurl
        do { options = try Swurl.parse(Arguments.normalized(CommandLine.arguments.dropFirst())) } catch { return refuse(error) }
        if options.user != nil || options.proxyUser != nil || options.bearer != nil { Arguments.hideSecrets() }
        if options.showsVersion {
            writeAll(STDOUT_FILENO, [UInt8]("""
            swurl \(version) (\(architecture)-apple-macos) HTTPBytes
            Protocols: http https
            Features: brotli HTTP2 IPv6 Largefile SSL UnixSockets zstd

            """.utf8))
            return 0
        }
        var messages = Messages(isSilent: options.silent, showsErrors: options.showError, isVerbose: options.verbose)
        if let path = options.standardError {
            messages.descriptor = path == "-" ? STDOUT_FILENO : openFile([UInt8](path.utf8), O_WRONLY | O_CREAT | O_TRUNC)
            if messages.descriptor < 0 {
                messages.descriptor = STDERR_FILENO
                messages.warning("Failed to open \(path)")
            }
        }
        do {
            let session = try Session(options, messages)
            return session.run()
        } catch {
            // Said already.
            if error.message.isEmpty { return error.code.rawValue }
            messages.show(error)
            return error.code.rawValue
        }
    }

    /// Help and the version, which the parser "throws" too, or a command line it can't read.
    private static func refuse(_ error: any Error) -> Int32 {
        if Swurl.exitCode(for: error) == .success {
            writeAll(STDOUT_FILENO, [UInt8]((Swurl.fullMessage(for: error) + "\n").utf8))
            return 0
        }
        Messages().error("\(reason(error))\nswurl: try 'swurl --help' for more information")
        return 2
    }

    /// What's wrong with a command line, in curl's words where the parser's say the same.
    private static func reason(_ error: any Error) -> String {
        if let failure = error as? ArgumentFailure { return "option \(failure.option): \(failure.reason)" }
        let message = Swurl.message(for: error)
        // `Unknown option '--x'. Did you mean …`
        if message.hasPrefix("Unknown option '"), let name = message.split(separator: "'").dropFirst().first { return "option \(name): is unknown" }
        // `The value 'x' is invalid for '-m <max-time>': why`
        if message.hasPrefix("The value '"), let option = message.firstRange(of: "' is invalid for '") {
            let name = message[option.upperBound...].prefix { $0 != " " && $0 != "'" }
            let why = message.firstRange(of: "': ").map { String(message[$0.upperBound...]) } ?? "expected a proper numerical parameter"
            return "option \(name): \(why)"
        }
        return message
    }

    private static var architecture: String {
        #if arch(arm64)
        "aarch64"
        #else
        "x86_64"
        #endif
    }
}
