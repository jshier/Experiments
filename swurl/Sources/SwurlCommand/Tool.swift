import ArgumentParser
import Darwin
import FileBytes
import HTTPBytes
import SwurlCore

/// The program: a command line in, an exit code out.
public enum SwurlTool {
    /// The options as the parser describes them, in JSON: what `Arguments`' tables are checked against.
    package static var optionsDescription: String { Swurl._dumpHelp() }

    /// Runs the command line and ends the process.
    public static func main() -> Never {
        FileIO.openStandardDescriptors()
        // A closed pipe is an error to report (23), not the end.
        signal(SIGPIPE, SIG_IGN)
        // Nothing here waits to be flushed or closed (output is written as it comes), so the process ends at once.
        _exit(run())
    }

    static func run() -> Int32 {
        let operations: [Swurl]
        do { operations = try Arguments.operations(CommandLineText.arguments.dropFirst(), hideSecrets: Arguments.hideSecrets).map(parse) } catch { return refuse(error) }
        // (The options for the whole command are in each.)
        let options = operations[0]
        if options.showsVersion {
            writeAll(STDOUT_FILENO, [UInt8]("""
            swurl \(SwurlVersion.version) (\(SwurlVersion.build)) \(architecture)-apple-macos HTTPBytes
            Protocols: http https ws wss
            Features: alt-svc brotli GSS-API HSTS HTTP2 HTTP3 HTTPS-proxy IPv6 Kerberos Largefile libz SPNEGO SSL UnixSockets zstd

            """.utf8))
            return 0
        }
        var messages = Messages(isSilent: options.silent, showsErrors: options.showError, isVerbose: options.verbose || options.trace != nil || options.traceASCII != nil)
        if let path = options.standardError {
            messages.descriptor = path == "-" ? STDOUT_FILENO : FileIO.open(path.commandLineBytes, O_WRONLY | O_CREAT | O_TRUNC)
            if messages.descriptor < 0 {
                messages.descriptor = STDERR_FILENO
                messages.warning("Failed to open \(path)")
            }
        }
        messages.trace = trace(options, messages)
        var session: Session?, code: Int32 = 0
        do { for options in operations { try Session.check(options, messages) } } catch {
            messages.show(error)
            return error.code.rawValue
        }
        if let first = operations.first, first.parallel { return ParallelRun(operations, messages).run() }
        for options in operations {
            do {
                session = try Session(options, messages, after: session)
                code = session!.run()
            } catch {
                // (Nothing to say: it's been said.)
                if !error.message.isEmpty { messages.show(error) }
                return error.code.rawValue
            }
            if code != 0, options.failEarly { break }
        }
        return code
    }

    /// Reads one operation's options.
    private static func parse(_ operation: [String]) throws -> Swurl {
        let lists = Arguments.lists(operation)
        var options = try Swurl.parse(lists.options)
        options.allURLs = lists.urls
        options.outputs = lists.outputs.map(Ordered.parse)
        options.uploads = lists.uploads
        return options
    }

    /// What `-v`, `--trace`, or `--trace-ascii` asks for: the last of them, which the arguments' reader leaves.
    private static func trace(_ options: Swurl, _ messages: Messages) -> Trace? {
        guard let path = options.trace ?? options.traceASCII else {
            return options.verbose ? Trace(.plain, showsTime: options.traceTime, showsIDs: options.traceIDs, descriptor: messages.descriptor) : nil
        }
        let descriptor: Int32 = switch path {
        case "-": STDOUT_FILENO
        case "%": messages.descriptor
        default: FileIO.open(path.commandLineBytes, O_WRONLY | O_CREAT | O_TRUNC)
        }
        guard descriptor >= 0 else {
            messages.warning("Failed to create/open output")
            return nil
        }
        return Trace(options.trace != nil ? .hexadecimal : .ascii, showsTime: options.traceTime, showsIDs: options.traceIDs, descriptor: descriptor)
    }

    /// `--generate-completion-script SHELL`, the parser's own option, which `Arguments` doesn't know: looked for only once a command line is refused, so that
    /// no other pays for it.
    private static func completionScript() -> String? {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, arguments[1] == "--generate-completion-script", let shell = CompletionShell(rawValue: arguments[2]) else { return nil }
        return Swurl.completionScript(for: shell)
    }

    /// Help, which the arguments' reader "throws" too, or a command line that can't be read.
    private static func refuse(_ error: any Error) -> Int32 {
        if let subject = (error as? ArgumentFailure)?.helpSubject {
            let help = Help.text(about: subject, columns: TerminalWidth.columns)
            writeAll(help.isMistake ? STDERR_FILENO : STDOUT_FILENO, help.text.commandLineBytes)
            return 0
        }
        if let script = completionScript() {
            writeAll(STDOUT_FILENO, [UInt8]((script + "\n").utf8))
            return 0
        }
        Messages().error("\(reason(error))\nswurl: try 'swurl --help' for more information")
        return (error as? ArgumentFailure)?.code ?? 2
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
            // (Two lines, for this one.)
            if why == "unsupported --rate unit" { return "\(why)\nswurl: option \(name): is badly used here" }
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
