internal import Bytes
internal import BytesCrypto
internal import BytesTerminal
internal import Darwin
internal import FileBytes
internal import SwerfCore

/// The program: a command line in, an exit code out.
package enum SwerfTool {
    /// Name and version, as reports have them. iperf3's version comes along for whoever looks for it there.
    package static let title = "swerf \(SwerfVersion.version) (iperf \(TestSettings.protocolVersion))"

    /// `uname -a`, as iperf3 has it.
    package static let system: String = {
        var names = utsname()
        // Unsafe: `uname` fills the structure. Safe: it's the type it takes.
        guard unsafe uname(&names) == 0 else { return "" }
        func text<Field>(_ field: Field) -> String { withUnsafeBytes(of: field) { unsafe String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        return [text(names.sysname), text(names.nodename), text(names.release), text(names.version), text(names.machine)].joined(separator: " ")
    }()

    private static let terminating = [SIGINT, SIGTERM, SIGHUP]

    /// Runs the command line and ends the process.
    package static func main() -> Never {
        // (One that's closed would be a connection, to whoever has something to say.)
        FileIO.openStandardDescriptors()
        _exit(run(Array(CommandLine.arguments.dropFirst())))
    }

    private static func put(_ text: String, _ descriptor: Int32 = STDOUT_FILENO) { _ = FileIO.writeAll(descriptor, text.utf8Span.span.bytes) }

    private static func run(_ arguments: [String]) -> Int32 {
        // A closed pipe, and a closed connection, are errors to tell of, not the end.
        signal(SIGPIPE, SIG_IGN)
        let read = Arguments(arguments)
        for notice in read.notices { put("\(notice)\n") }
        let invocation: Invocation
        do {
            guard read.end == .complete else {
                // (What's wrong before it comes first.)
                try Invocation.check(read.options)
                return end(read.end)
            }
            invocation = try Invocation(read.options, readPassword: password)
        } catch {
            return refuse(error.message)
        }
        for warning in invocation.warnings { put("warning: \(warning)\n", STDERR_FILENO) }

        var descriptor = STDOUT_FILENO
        // (Before there's a queue or a thread: neither is there any more in the process that goes on.)
        if invocation.isDaemon, !becomeDaemon() { return fail("error - \(TestFailure(.daemon, systemError: errno).message)") }
        if let path = invocation.logFile {
            descriptor = FileIO.open([UInt8](path.utf8), O_WRONLY | O_CREAT | O_APPEND)
            guard descriptor >= 0 else { return fail("error - \(TestFailure(.logFile, systemError: errno).message)") }
        }
        let output = Output(descriptor, errors: invocation.logFile == nil ? STDERR_FILENO : descriptor, timestampFormat: invocation.report.timestampFormat, endingWith: terminating)
        if let path = invocation.processFile, let message = writeProcessFile(path) { return fail(message) }
        defer { if let path = invocation.processFile { unsafe unlink(path) } }

        let reporter = Reporter(output, invocation.report)
        switch invocation.role {
        case let .client(options, settings, credentials): return runClient(options, settings, credentials, reporter)
        case let .server(options, authorization): return runServer(options, authorization, reporter, invocation)
        }
    }

    // MARK: The roles

    private static func runClient(_ options: ClientOptions, _ settings: TestSettings, _ credentials: ClientCredentials?, _ reporter: Reporter) -> Int32 {
        reporter.beginClient(settings.title)
        do throws(TestFailure) {
            var makeToken: (() throws(TestFailure) -> String)?
            if let credentials { makeToken = { () throws(TestFailure) in try credentials.token() } }
            try Client(options, settings, reporter, makeToken: makeToken, catching: terminating).run()
            reporter.finish()
            return 0
        } catch {
            return finish(error, reporter, as: .clientTerminated)
        }
    }

    private static func runServer(_ options: ServerOptions, _ authorization: ServerAuthorization?, _ reporter: Reporter, _ invocation: Invocation) -> Int32 {
        var authorize: ((String?, Test) -> Bool)?
        if let authorization {
            authorize = { token, _ in
                let outcome = authorization.check(token), isDebugging = invocation.report.debugLevel > 0
                switch outcome {
                case let .accepted(user, time):
                    if isDebugging { reporter.output.report("Authentication succeeded for user '\(user)' ts \(time)") }
                    return true
                case let .refused(code, user, time):
                    if isDebugging { reporter.output.report("Authentication failed with return code \(code) for user '\(user)' ts \(time)") }
                    return false
                case .unreadable: return false
                }
            }
        }
        let server = Server(options, reporter, authorize: authorize, catching: terminating)
        while true {
            do throws(TestFailure) {
                reporter.isIdle = try server.runTest() == .idle
                if !reporter.isIdle { reporter.finish() }
                if invocation.isOneOff, !reporter.isIdle { return 0 }
            } catch {
                reporter.isIdle = false
                if error.code == .interrupted { return finish(error, reporter, as: .serverTerminated) }
                show(error, reporter)
                if error.code == .listening {
                    reporter.output.error("exiting")
                    return 1
                }
                // Somebody who wasn't let in isn't the one client there may be.
                if invocation.isOneOff, error.code != .authorization { return 0 }
            }
        }
    }

    /// The end of a program that a failure, or a signal, has ended.
    private static func finish(_ failure: TestFailure, _ reporter: Reporter, as end: TestFailure.Code) -> Int32 {
        guard failure.code == .interrupted else {
            show(failure, reporter)
            return 1
        }
        // Unsafe: C's text. Safe: it ends in a zero, and is copied.
        let name = unsafe strsignal(failure.signal).map { unsafe String(cString: $0) } ?? ""
        let text = "interrupt - \(TestFailure(end).message) by signal \(name)(\(failure.signal))"
        if reporter.isJSON { reporter.finish(error: text) } else { reporter.output.error(text) }
        return 0
    }

    private static func show(_ failure: TestFailure, _ reporter: Reporter) {
        if reporter.isJSON { reporter.finish(error: failure.message) } else { reporter.output.error("error - \(failure.message)") }
    }

    // MARK: Before there's a test

    private static func end(_ end: Arguments.End) -> Int32 {
        switch end {
        case .complete: return 0
        case .version:
            put("""
            swerf \(SwerfVersion.version) (\(SwerfVersion.build)) iperf \(TestSettings.protocolVersion)
            \(system)
            Optional features available: sendfile / zerocopy, socket pacing, authentication, bind to device, support IPv4 don't fragment, POSIX threads

            """)
            return 0
        case .help:
            put(Help.text)
            return 0
        case let .unreadable(message):
            put("\(message.map { "swerf: \($0)\n" } ?? "")\n\(Help.usage)", STDERR_FILENO)
            return 1
        case let .failure(code): return refuse(TestFailure(code).message)
        }
    }

    private static func refuse(_ message: String) -> Int32 {
        put("swerf: parameter error - \(message)\n\n\(Help.usage)", STDERR_FILENO)
        return 1
    }

    private static func fail(_ message: String) -> Int32 {
        put("swerf: \(message)\n", STDERR_FILENO)
        return 1
    }

    /// `daemon(3)`, the working folder left as it is, which Swift can't call.
    private static func becomeDaemon() -> Bool {
        typealias Function = @convention(c) (Int32, Int32) -> Int32
        // Unsafe: a function found by name, called as what it is. Safe: `daemon` takes two numbers and returns one, since 4.4BSD.
        guard let symbol = unsafe dlsym(UnsafeMutableRawPointer(bitPattern: -2), "daemon") else { return false }
        return unsafe unsafeBitCast(symbol, to: Function.self)(1, 0) == 0
    }

    /// - Returns: What went wrong, if something did.
    private static func writeProcessFile(_ path: String) -> String? {
        let bytes = [UInt8](path.utf8)
        if let text = try? FileIO.contents(of: bytes, limit: 64), let number = Int32(String(decoding: text.prefix { 0x30...0x39 ~= $0 }, as: UTF8.self)), number > 0, kill(number, 0) == 0 {
            return "Another instance of swerf appears to be running"
        }
        let descriptor = FileIO.open(bytes, O_WRONLY | O_CREAT | O_TRUNC, mode: 0o600)
        guard descriptor >= 0 else { return "error - \(TestFailure(.processFile, systemError: errno).message)" }
        defer { close(descriptor) }
        let failure = FileIO.writeAll(descriptor, "\(getpid())".utf8Span.span.bytes)
        return failure == 0 ? nil : "error - \(TestFailure(.processFile, systemError: failure).message)"
    }

    /// `IPERF3_PASSWORD`, or what somebody types, where there's somebody at standard input.
    private static func password() -> String? {
        // Unsafe: C's text. Safe: it ends in a zero, and is copied.
        if let text = unsafe getenv("IPERF3_PASSWORD") { return unsafe String(cString: text) }
        guard isatty(STDIN_FILENO) == 1 else { return nil }
        // (Signals wait until the terminal is as it was, and then do what they would have.)
        let signals = SignalWatch(terminating)
        var ending: Int32?
        func isInterrupted() -> Bool {
            do throws(TestFailure) { try signals.check() } catch { ending = error.signal }
            return ending != nil
        }
        let answer = PasswordPrompt.read("Password: ", isInterrupted: isInterrupted)
        if case .interruptedByKey = answer { ending = SIGINT }
        if ending != nil || isInterrupted() { end(by: ending!) }
        for signal in terminating { Darwin.signal(signal, SIG_DFL) }
        guard case let .text(password) = answer else { return nil }
        return password.withBytes { bytes in String(decoding: bytes, as: UTF8.self) }
    }

    /// Ends the process as a signal does that nobody catches.
    private static func end(by signal: Int32) -> Never {
        Darwin.signal(signal, SIG_DFL)
        raise(signal)
        _exit(128 + signal)
    }
}
