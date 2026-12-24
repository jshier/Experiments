import BytesTestSupport
import Darwin
import Foundation
import Testing

/// A command line run through curl and swurl, and what each left compared.
///
/// In arguments, scripts, and files `{0}` is the first server's address (`127.0.0.1:PORT`), `{1}` the second's, and `{p0}` a port
/// alone; every port has five digits, so lengths don't change.
struct Parity: Sendable, CustomTestStringConvertible {
    /// What's compared.
    struct Parts: OptionSet, Sendable, CustomStringConvertible {
        let rawValue: Int
        static let requests = Self(rawValue: 1)
        static let output = Self(rawValue: 2)
        static let messages = Self(rawValue: 4)
        static let files = Self(rawValue: 8)
        static let connections = Self(rawValue: 16)
        static let exitCode = Self(rawValue: 32)

        var description: String {
            let names: [(Self, String)] = [
                (.requests, "requests"), (.output, "output"), (.messages, "messages"), (.files, "files"), (.connections, "connections"),
                (.exitCode, "exit code"),
            ]
            return names.filter { contains($0.0) }.map(\.1).joined(separator: ", ")
        }
    }

    /// What isn't the same twice, even for one program, and so isn't compared (or not all of it).
    enum Quirk: Sendable {
        /// The server doesn't read the body: how much of it left is a matter of timing. Heads only.
        case unreadBody
        /// `-v`: the request and response lines, not the remarks (`* …`) between them.
        case verbose
        /// The progress meter: its totals, not its speeds and times.
        case meter
        /// Files' modification times are compared too.
        case times
        /// Transfers side by side (`-Z`): what's sent and shown, in whatever order.
        case unordered
    }

    /// One server's connections.
    typealias Script = [[ScriptedServer.Step]]

    var name: String
    var arguments: [String]
    var servers: [Script]
    var address = ScriptedServer.Address.ipv4
    var input: [UInt8]?
    var files: [String: [UInt8]]
    var environment: [String: String]
    var quirks: [Quirk]

    /// - Parameters:
    ///   - command: The arguments, separated by spaces; `'…'` keeps some together.
    ///   - servers: Empty: one that answers ten requests on each of three connections with `ok`.
    init(
        _ name: String, _ command: String, _ servers: Script..., address: ScriptedServer.Address = .ipv4, input: [UInt8]? = nil,
        files: [String: [UInt8]] = [:], environment: [String: String] = [:], quirks: [Quirk] = []
    ) {
        self.name = name
        arguments = Self.split(command)
        self.servers = servers.isEmpty ? [Array(repeating: Array(repeating: answer(http()), count: 10).flatMap(\.self), count: 3)] : servers
        self.address = address
        self.input = input
        self.files = files
        self.environment = environment
        self.quirks = quirks
    }

    var testDescription: String { name }

    func with(_ quirk: Quirk) -> Self {
        var copy = self
        copy.quirks.append(quirk)
        return copy
    }

    private static func split(_ command: String) -> [String] {
        var result: [String] = [], current = "", isQuoted = false, isOpen = false
        for character in command {
            switch character {
            case "'":
                isQuoted.toggle()
                isOpen = true
            case " " where !isQuoted:
                if isOpen { result.append(current) }
                (current, isOpen) = ("", false)
            default:
                current.append(character)
                isOpen = true
            }
        }
        if isOpen { result.append(current) }
        return result
    }
}

// MARK: - Scripts

func bytes(_ text: String) -> [UInt8] { [UInt8](text.utf8) }

/// A response with its length.
func http(_ status: String = "200 OK", _ fields: String..., body: String = "ok\n") -> [UInt8] {
    bytes((["HTTP/1.1 \(status)"] + fields + ["Content-Length: \(body.utf8.count)"]).map { $0 + "\r\n" }.joined() + "\r\n" + body)
}

func http(_ status: String = "200 OK", _ fields: String..., data: [UInt8]) -> [UInt8] {
    bytes((["HTTP/1.1 \(status)"] + fields + ["Content-Length: \(data.count)"]).map { $0 + "\r\n" }.joined() + "\r\n") + data
}

/// A redirect.
func redirect(_ status: Int, _ location: String, _ fields: String...) -> [UInt8] {
    bytes((["HTTP/1.1 \(status) Moved", "Location: \(location)"] + fields + ["Content-Length: 5"]).map { $0 + "\r\n" }.joined() + "\r\nmoved")
}

/// Reads a request and sends each of `responses`, on one connection.
func answer(_ responses: [UInt8]...) -> [ScriptedServer.Step] { responses.flatMap { [.readRequest, .send($0)] } }

/// Reads a request, sends exactly `text`, and closes.
func raw(_ text: String) -> [ScriptedServer.Step] { [.readRequest, .send(bytes(text)), .close] }

// MARK: - Running

/// The two programs.
enum ParityPrograms {
    static let curl: String? = {
        let path = "\(ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew")/opt/curl/bin/curl"
        return access(path, X_OK) == 0 ? path : nil
    }()

    /// Beside the test bundle (`….xctest/Contents/MacOS/…`).
    static let swurl: String? = {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
        let parts = String(cString: name).split(separator: "/").dropLast(4)
        let path = "/" + parts.joined(separator: "/") + "/swurl"
        return access(path, X_OK) == 0 ? path : nil
    }()
}

/// What a run left.
struct ParityOutcome: Sendable {
    var requests: [[String]] = []
    var connections: [Int] = []
    var output: [UInt8] = []
    var messages = ""
    var files: [String] = []
    var exitCode: Int32 = 0

    func text(of part: Parity.Parts) -> String {
        let text = switch part {
        case .requests: requests.enumerated().map { "server \($0): " + $1.joined(separator: "\n---\n") }.joined(separator: "\n")
        case .output: String(decoding: output, as: UTF8.self)
        case .messages: messages
        case .files: files.joined(separator: "\n")
        case .connections: "\(connections)"
        default: "\(exitCode)"
        }
        return text.count > 1500 ? text.prefix(1500) + "… (\(text.count) in all)" : text
    }

    func differences(from other: Self) -> Parity.Parts {
        var parts: Parity.Parts = []
        if requests != other.requests { parts.insert(.requests) }
        if output != other.output { parts.insert(.output) }
        if messages != other.messages { parts.insert(.messages) }
        if files != other.files { parts.insert(.files) }
        if connections != other.connections { parts.insert(.connections) }
        if exitCode != other.exitCode { parts.insert(.exitCode) }
        return parts
    }
}

extension Parity {
    /// Runs both programs and records what differs.
    ///
    /// - Parameter allowsFewer: Whether what's expected to differ may be the same.
    func check(timeout: Int32 = 20000, allowsFewer: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let curl = try run(#require(ParityPrograms.curl), timeout: timeout)
        let swurl = try run(#require(ParityPrograms.swurl), timeout: timeout)
        let expected = exception?.parts ?? []
        let parts = swurl.differences(from: curl)
        // Alike in that neither ended is no success.
        let isHung = curl.exitCode == ParityProcess.hung || swurl.exitCode == ParityProcess.hung
        let allowsFewer = allowsFewer || exception?.isOccasional ?? false
        guard isHung || (allowsFewer ? !parts.isSubset(of: expected) : parts != expected) else { return }
        var text = "\(name): \(arguments.map { $0.contains(" ") || $0.isEmpty ? "'\($0)'" : $0 }.joined(separator: " "))"
        if !allowsFewer, !parts.isSuperset(of: expected) { text += "\nno longer differs: \(expected.subtracting(parts)) (\(exception?.reason ?? ""))" }
        if isHung { text += "\nhung: curl \(curl.exitCode), swurl \(swurl.exitCode)" }
        for part in [Parts.requests, .connections, .output, .messages, .files, .exitCode] where parts.subtracting(expected).contains(part) {
            text += "\n== \(part)\n-- curl:\n\(curl.text(of: part))\n-- swurl:\n\(swurl.text(of: part))"
        }
        Issue.record(Comment(rawValue: text), sourceLocation: sourceLocation)
    }

    /// Runs one program, in folders of its own, against servers of its own.
    func run(_ program: String, timeout: Int32) throws -> ParityOutcome {
        let directory = try TemporaryDirectory(prefix: "swurl")
        defer { directory.remove() }
        let root = directory.url.path(percentEncoded: false)
        for folder in ["home", "work"] { mkdir("\(root)/\(folder)", 0o755) }

        // Servers, then what names them.
        let gates = ScriptedServer.Gates()
        var address = address, socketPath = ""
        if case .unix = address {
            // Short: a Unix socket's path has 104 bytes at most.
            socketPath = "/tmp/swurl-\(UInt32.random(in: 0 ... .max)).socket"
            address = .unix(path: socketPath)
        }
        defer { if !socketPath.isEmpty { unlink(socketPath) } }
        let running = try servers.map { _ in try ScriptedServer(address, gates: gates) }
        let host = if case .ipv6 = address { "[::1]" } else { "127.0.0.1" }
        var names: [(name: String, value: String)] = [("{socket}", socketPath)]
        for (index, server) in running.enumerated() {
            names.append(("{\(index)}", "\(host):\(server.port)"))
            if server.port != 0 { names.append(("{p\(index)}", "\(server.port)")) }
        }
        func fill(_ text: String) -> String {
            guard text.utf8.contains(UInt8(ascii: "{")) else { return text }
            return names.reduce(text) { $0.replacing($1.name, with: $1.value) }
        }
        func fill(_ bytes: [UInt8]) -> [UInt8] {
            guard bytes.count < 4096, bytes.offset(of: [UInt8(ascii: "{")], from: 0) != nil, let text = String(validating: bytes, as: UTF8.self) else { return bytes }
            return [UInt8](fill(text).utf8)
        }
        for (name, contents) in files {
            let path = "\(root)/work/\(name)"
            if let slash = path.lastIndex(of: "/") { try FileManager.default.createDirectory(atPath: String(path[..<slash]), withIntermediateDirectories: true) }
            if !name.hasSuffix("/") { try Data(fill(contents)).write(to: URL(filePath: path)) }
        }
        for (server, script) in zip(running, servers) {
            server.start(script.map { steps in
                steps.map { step in
                    switch step {
                    case let .send(bytes): .send(fill(bytes))
                    case let .sendInPieces(bytes, size): .sendInPieces(fill(bytes), size)
                    default: step
                    }
                }
            })
        }

        // `-q`: no ~/.curlrc, whatever is at home.
        let result = try ParityProcess.run(
            program, ["-q"] + arguments.map { fill($0) }, in: "\(root)/work", input: input.map { fill($0) },
            environment: ["HOME": "\(root)/home", "PATH": "/usr/bin:/bin"].merging(environment.mapValues { fill($0) }) { $1 }, timeout: timeout
        )

        var outcome = ParityOutcome()
        func normal(_ text: String) -> String {
            var text = text
            for (name, value) in names where !value.isEmpty && !name.hasPrefix("{p") { text = text.replacing(value, with: name) }
            for (name, value) in names where !value.isEmpty { text = text.replacing(value, with: name) }
            // (The connection's own port, in HAProxy's line.)
            text = text.replacing(#/(PROXY TCP.*) \d+ \{/#) { "\($0.1) PORT {" }
            return Self.withoutProduct(text)
        }
        for server in running {
            // One that sent nothing isn't counted: whether the server ever saw it is a race its client can win.
            let connections = server.stop().filter { !$0.isEmpty }
            outcome.connections.append(connections.count)
            outcome.requests.append(connections.map { normal(Self.judgingDigests(Self.requests(in: $0, headsOnly: quirks.contains { if case .unreadBody = $0 { true } else { false } }))) })
        }
        outcome.output = result.output.count < 1 << 16 ? bytes(normal(String(decoding: result.output, as: UTF8.self))) : result.output
        outcome.messages = messages(normal(Self.judgingDigests(String(decoding: result.errors, as: UTF8.self))))
        outcome.files = try Self.tree(root, normal, times: quirks.contains { if case .times = $0 { true } else { false } })
        outcome.exitCode = result.exitCode
        if quirks.contains(where: { if case .unordered = $0 { true } else { false } }) {
            outcome.requests = outcome.requests.map { $0.flatMap { $0.split(separator: "\n===\n").map(String.init) }.sorted() }
            outcome.output = bytes(String(decoding: outcome.output, as: UTF8.self).split(separator: "\n").sorted().joined(separator: "\n"))
            outcome.messages = outcome.messages.split(separator: "\n").sorted().joined(separator: "\n")
        }
        return outcome
    }

    // MARK: What isn't compared

    /// The requests of one connection: chunks joined, multipart boundaries and the product replaced.
    private static func requests(in received: [UInt8], headsOnly: Bool) -> String {
        var text = "", used = 0
        while let end = received.offset(of: [0x0D, 0x0A, 0x0D, 0x0A], from: used) {
            var headBytes = Array(received[used..<(end + 4)])
            used = end + 4
            let head = RecordedHead(headBytes[...])
            var body: [UInt8] = []
            if head.isChunked {
                while let line = received.offset(of: [0x0D, 0x0A], from: used), let size = Int(String(decoding: received[used..<line], as: UTF8.self), radix: 16) {
                    let start = min(line + 2, received.count), stop = min(start + size, received.count)
                    body += Array(received[start..<stop])
                    // The line end after a chunk, or after the last one.
                    used = min(stop + 2, received.count)
                    if size == 0 { break }
                }
                body += bytes("{end of chunks}")
            } else if head.value("expect") != nil, ["PUT ", "POST "].contains(where: { received[used...].starts(with: $0.utf8) }) {
                // The body the server didn't ask for: the next request follows.
            } else {
                let stop = min(used + head.contentLength, received.count)
                body = Array(received[used..<stop])
                used = stop
            }
            if head.value("content-type")?.hasPrefix("multipart/") ?? false {
                hideBoundaries(in: &headBytes)
                hideBoundaries(in: &body)
            }
            text += String(decoding: headBytes, as: UTF8.self)
            if headsOnly { return text }
            text += (body.count > 1 << 16 ? "\(body.count) bytes, hash \(body.hashValue)" : String(decoding: body, as: UTF8.self)) + "\n===\n"
        }
        return text + String(decoding: received[used...], as: UTF8.self)
    }

    /// curl's boundaries are 24 dashes and 22 letters and digits, those of nested parts too.
    private static func hideBoundaries(in bytes: inout [UInt8]) {
        let dashes = [UInt8](repeating: UInt8(ascii: "-"), count: 24)
        var start = 0
        while let found = bytes.offset(of: dashes, from: start) {
            start = found + dashes.count
            while start < bytes.count, bytes[start] == UInt8(ascii: "-") { start += 1 }
            for index in start..<min(start + 22, bytes.count) { bytes[index] = UInt8(ascii: "b") }
        }
    }

    private static func withoutProduct(_ text: String) -> String {
        text.replacing("swurl/0.1.0", with: "curl/8.24.0").replacing("swurl", with: "curl")
    }

    private func messages(_ text: String) -> String {
        var text = text
        for quirk in quirks {
            switch quirk {
            case .verbose:
                // By scalars: "\r\n" is one character, which a split at "\n" passes over.
                text = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }.filter { !$0.hasPrefix("* ") }.joined(separator: "\n")
            case .meter:
                // The heads, and the last state of the meter: percentages and totals.
                var lines: [String] = []
                for line in text.split(separator: "\n") {
                    guard let last = line.split(separator: "\r").last(where: { !$0.isEmpty }), line.utf8.contains(0x0D) else {
                        lines.append(String(line))
                        continue
                    }
                    lines.append(last.split(separator: " ").prefix(6).joined(separator: " "))
                }
                text = lines.joined(separator: "\n")
            default: break
            }
        }
        // swurl has no --manual.
        text = text.replacing(" or 'curl --manual'", with: "")
        // `after 12 ms`, `after 1001 milliseconds`.
        for unit in [" ms", " milliseconds"] {
            var result = "", rest = text[...]
            while let match = rest.firstRange(of: unit) {
                var before = rest[..<match.lowerBound]
                while before.last?.isNumber == true { before.removeLast() }
                result += before + "N" + unit
                rest = rest[match.upperBound...]
            }
            text = result + rest
        }
        return text
    }

    /// Every file under `root`, with its contents.
    private static func tree(_ root: String, _ normal: (String) -> String, times: Bool) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root).sorted().map { path in
            var information = stat()
            lstat("\(root)/\(path)", &information)
            guard information.st_mode & S_IFMT == S_IFREG else { return "\(path)/" }
            let contents = try [UInt8](Data(contentsOf: URL(filePath: "\(root)/\(path)")))
            let text = contents.count > 1 << 16 ? "\(contents.count) bytes, hash \(contents.hashValue)" : normal(String(decoding: contents, as: UTF8.self))
            return "\(path) \(String(information.st_mode & 0o777, radix: 8))\(times ? " \(information.st_mtimespec.tv_sec)" : ""): \(text)"
        }
    }
}

// MARK: - A process

/// Runs a program with its own folder and environment, `posix_spawn`ed: descriptors other tests have open aren't inherited, and
/// one thread moves all three streams.
enum ParityProcess {
    struct Result { var output: [UInt8] = [], errors: [UInt8] = [], exitCode: Int32 = 0 }
    struct Failure: Error { var call: String, code: Int32 }
    /// The exit code of a program that had to be stopped.
    static let hung: Int32 = -9

    /// - Parameter timeout: Milliseconds without a byte in or out after which it's hung, and killed: exit code ``hung``.
    static func run(_ program: String, _ arguments: [String], in directory: String, input: [UInt8]?, environment: [String: String], timeout: Int32) throws -> Result {
        var standardInput: [Int32] = [-1, -1], output: [Int32] = [-1, -1], errors: [Int32] = [-1, -1]
        guard pipe(&output) == 0, pipe(&errors) == 0, input == nil || pipe(&standardInput) == 0 else { throw Failure(call: "pipe", code: errno) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if input == nil { posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) } else { posix_spawn_file_actions_adddup2(&actions, standardInput[0], 0) }
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
        posix_spawn_file_actions_addchdir(&actions, directory)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)

        var argumentPointers = ([program] + arguments).map { strdup($0) } + [nil]
        var environmentPointers = environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { for pointer in argumentPointers + environmentPointers { free(pointer) } }
        var identifier: pid_t = 0
        let code = posix_spawn(&identifier, program, &actions, &attributes, &argumentPointers, &environmentPointers)
        close(output[1])
        close(errors[1])
        if input != nil { close(standardInput[0]) }
        guard code == 0 else { throw Failure(call: "posix_spawn", code: code) }

        var result = Result(), sent = 0, isKilled = false
        var entries = [
            pollfd(fd: output[0], events: Int16(POLLIN), revents: 0), pollfd(fd: errors[0], events: Int16(POLLIN), revents: 0),
            pollfd(fd: standardInput[1], events: Int16(POLLOUT), revents: 0),
        ]
        if input != nil {
            _ = fcntl(standardInput[1], F_SETFL, O_NONBLOCK)
            _ = fcntl(standardInput[1], F_SETNOSIGPIPE, 1)
        }
        while entries[0].fd >= 0 || entries[1].fd >= 0 {
            if poll(&entries, 3, timeout) == 0 {
                kill(identifier, SIGKILL)
                isKilled = true
            }
            if entries[2].fd >= 0, entries[2].revents != 0, let input {
                let count = input[sent...].withUnsafeBytes { write(entries[2].fd, $0.baseAddress, $0.count) }
                if count > 0 { sent += count }
                if sent == input.count || count < 0 && errno != EAGAIN {
                    close(entries[2].fd)
                    entries[2].fd = -1
                }
            }
            if !read(&entries[0], &result.output) { entries[0].fd = -1 }
            if !read(&entries[1], &result.errors) { entries[1].fd = -1 }
        }
        if entries[2].fd >= 0 { close(entries[2].fd) }
        close(output[0])
        close(errors[0])
        var state: Int32 = 0
        while waitpid(identifier, &state, 0) < 0, errno == EINTR {}
        result.exitCode = isKilled ? hung : state & 0x7F == 0 ? state >> 8 & 0xFF : -(state & 0x7F)
        return result
    }

    private static func read(_ entry: inout pollfd, _ bytes: inout [UInt8]) -> Bool {
        guard entry.fd >= 0, entry.revents != 0 else { return true }
        let room = 64 << 10
        var isOpen = false
        bytes += [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
            count = max(Darwin.read(entry.fd, buffer.baseAddress, room), 0)
            isOpen = count > 0
        }
        return isOpen
    }
}
