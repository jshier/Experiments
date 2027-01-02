import BytesTestSupport
import Darwin
import Foundation
import SwurlCommand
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
    /// A line for `/bin/sh` in which `"$@"` is the program and its arguments: for what those can't say (descriptors that are closed, pipes with names, bytes that are no text).
    var shell: String?
    var quirks: [Quirk]

    /// - Parameters:
    ///   - command: The arguments, separated by spaces; `'…'` keeps some together.
    ///   - servers: Empty: one that answers ten requests on each of three connections with `ok`.
    ///   - shell: ``shell``.
    init(
        _ name: String, _ command: String, _ servers: Script..., address: ScriptedServer.Address = .ipv4, input: [UInt8]? = nil,
        files: [String: [UInt8]] = [:], environment: [String: String] = [:], shell: String? = nil, quirks: [Quirk] = []
    ) {
        self.name = name
        arguments = Self.split(command)
        self.servers = servers.isEmpty ? [Array(repeating: Array(repeating: answer(http()), count: 10).flatMap(\.self), count: 3)] : servers
        self.address = address
        self.input = input
        self.files = files
        self.environment = environment
        self.shell = shell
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

    /// Whether dyld says what the program loads when it's asked: not with the Hardened Runtime, which what `SWURL_PARITY_PROGRAM` names may have.
    static var showsLibraries: Bool { ProcessInfo.processInfo.environment["SWURL_PARITY_PROGRAM"] == nil }

    /// Beside the test bundle (`….xctest/Contents/MacOS/…`), or what `SWURL_PARITY_PROGRAM` names: a build from before a fix, to see its cases fail; or one signed as it's released.
    static let swurl: String? = {
        if let path = ProcessInfo.processInfo.environment["SWURL_PARITY_PROGRAM"] { return path }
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
        let isHung = curl.exitCode == Program.hung || swurl.exitCode == Program.hung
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
        let filled = ["-q"] + arguments.map { fill($0) }
        let result = try Program.run(
            shell == nil ? program : "/bin/sh", shell.map { ["-c", fill($0), "sh", program] + filled } ?? filled,
            environment: ["HOME": "\(root)/home", "PATH": "/usr/bin:/bin"].merging(environment.mapValues { fill($0) }) { $1 }, isWholeEnvironment: true, input: input.map { fill($0) }, directory: "\(root)/work", timeout: .milliseconds(timeout)
        )

        var outcome = ParityOutcome()
        func normal(_ text: String) -> String {
            var text = text
            for (name, value) in names where !value.isEmpty && !name.hasPrefix("{p") { text = text.replacing(value, with: name) }
            for (name, value) in names where !value.isEmpty { text = Self.replacingNumber(value, with: name, in: text) }
            // (The connection's own port, in HAProxy's line.)
            text = text.replacing(#/(PROXY TCP.*) \d+ \{/#) { "\($0.1) PORT {" }
            // (Random, and the answer with it.)
            text = text.replacing(#/(Sec-WebSocket-(?:Key|Accept): )[A-Za-z0-9+\/=]{24,28}/#) { "\($0.1){random}" }
            return Self.withoutProduct(text)
        }
        for server in running {
            // One that sent nothing isn't counted: whether the server ever saw it is a race its client can win.
            let connections = server.stop().filter { !$0.isEmpty }
            outcome.connections.append(connections.count)
            outcome.requests.append(connections.map { normal(Self.judgingTokens(Self.judgingDigests(Self.requests(in: $0, headsOnly: quirks.contains { if case .unreadBody = $0 { true } else { false } })))) })
        }
        outcome.output = result.outputBytes.count < 1 << 16 ? bytes(normal(Self.text(result.outputBytes))) : result.outputBytes
        outcome.messages = messages(normal(Self.judgingDigests(Self.text(result.errorBytes))))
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

    /// Bytes as text that says what they are, those that are none too: `\xFF`.
    private static func text(_ bytes: some Collection<UInt8>) -> String {
        if let text = String(validating: bytes, as: UTF8.self) { return text }
        return bytes.map { $0 < 0x80 ? String(UnicodeScalar($0)) : "\\x" + String($0, radix: 16, uppercase: true) }.joined()
    }

    /// Replaces a port where it stands by itself: its digits may be in a longer number too, such as a body's hash.
    private static func replacingNumber(_ number: String, with name: String, in text: String) -> String {
        let digits: ClosedRange<Character> = "0"..."9"
        var replaced = "", rest = text.startIndex
        for range in text.ranges(of: number) {
            if range.lowerBound > text.startIndex, digits.contains(text[text.index(before: range.lowerBound)]) { continue }
            if range.upperBound < text.endIndex, digits.contains(text[range.upperBound]) { continue }
            replaced += text[rest..<range.lowerBound] + name
            rest = range.upperBound
        }
        return replaced + text[rest...]
    }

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
            text += Self.text(headBytes)
            if headsOnly { return text }
            text += (body.count > 1 << 16 ? "\(body.count) bytes, hash \(body.hashValue)" : Self.text(body)) + "\n===\n"
        }
        return text + Self.text(received[used...])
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
        text.replacing("swurl/\(SwurlVersion.version)", with: "curl/8.24.0").replacing("swurl", with: "curl")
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

    /// A file's extended attributes, but the one that the system gives every file a program makes.
    private static func attributes(_ path: String, _ normal: (String) -> String) -> String {
        var names = [CChar](repeating: 0, count: 4096)
        let count = listxattr(path, &names, names.count, XATTR_NOFOLLOW)
        guard count > 0 else { return "" }
        let listed = names.prefix(count).split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }
        return listed.filter { $0 != "com.apple.provenance" }.sorted().map { name in
            var value = [UInt8](repeating: 0, count: 4096)
            return " [\(name): \(normal(text(value.prefix(max(0, getxattr(path, name, &value, value.count, 0, XATTR_NOFOLLOW))))))]"
        }.joined()
    }

    /// Every file under `root`, with its contents and attributes.
    private static func tree(_ root: String, _ normal: (String) -> String, times: Bool) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root).sorted().map { path in
            var information = stat()
            lstat("\(root)/\(path)", &information)
            guard information.st_mode & S_IFMT == S_IFREG else { return "\(path)/" }
            let contents = try [UInt8](Data(contentsOf: URL(filePath: "\(root)/\(path)")))
            let text = contents.count > 1 << 16 ? "\(contents.count) bytes, hash \(contents.hashValue)" : normal(Self.text(contents))
            return "\(path) \(String(information.st_mode & 0o777, radix: 8))\(times ? " \(information.st_mtimespec.tv_sec)" : "")\(attributes("\(root)/\(path)", normal)): \(text)"
        }
    }
}
