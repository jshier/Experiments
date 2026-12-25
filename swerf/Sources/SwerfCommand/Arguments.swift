internal import BytesCommandLine
internal import Darwin
package import SwerfCore

/// The command line as `getopt_long` reads it for iperf3, spelled so that the parser reads it the same way.
///
/// The parser knows no unique beginnings of names (`--par 4`), no values that may be left out (`--debug`, `--debug=2`), and takes a value joined to a letter
/// only when the letter comes first (`-uP4`); and iperf3 looks at its options one after the other, so that the first thing that's wrong is what it tells. So
/// each option is written out here as `--name=value`, up to the first that ends it all.
package struct Arguments: Equatable {
    /// How the command line ends.
    package enum End: Equatable {
        case complete
        case version
        case help
        /// It can't be read: `getopt`'s line about it, if it has one.
        case unreadable(String?)
        /// An option that isn't allowed here, whatever comes after it.
        case failure(TestFailure.Code)
    }

    package var options: [String] = []
    package var end = End.complete
    /// What iperf3 says about an option as it reads it, with its results, not with its errors.
    package var notices: [String] = []

    typealias Option = CommandLineReader.Option

    /// iperf3's options on macOS, and swerf's own at the end.
    static let known: [Option] = [
        Option("port", "p", .required), Option("format", "f", .required), Option("interval", "i", .required), Option("daemon", "D"), Option("one-off", "1"),
        Option("verbose", "V"), Option("json", "J"), Option("json-stream"), Option("json-stream-full-output"), Option("version", "v"), Option("server", "s"),
        Option("client", "c", .required), Option("udp", "u"), Option("bitrate", "b", .required), Option("bandwidth", "b", .required),
        Option("server-bitrate-limit", nil, .required), Option("server-max-duration", nil, .required), Option("time", "t", .required),
        Option("bytes", "n", .required), Option("blockcount", "k", .required), Option("length", "l", .required), Option("parallel", "P", .required),
        Option("reverse", "R"), Option("bidir"), Option("window", "w", .required), Option("bind", "B", .required), Option("bind-dev", nil, .required),
        Option("cport", nil, .required), Option("set-mss", "M", .required), Option("no-delay", "N"), Option("version4", "4"), Option("version6", "6"),
        Option("tos", "S", .required), Option("dscp", nil, .required), Option("extra-data", nil, .required), Option("zerocopy", "Z"), Option("omit", "O", .required),
        Option("file", "F", .required), Option("repeating-payload"), Option("timestamps", nil, .optional), Option("title", "T", .required),
        Option("pidfile", "I", .required), Option("logfile", nil, .required), Option("forceflush"), Option("get-server-output"), Option("udp-counters-64bit"),
        Option("no-fq-socket-pacing"), Option("dont-fragment"), Option("skip-rx-copy"), Option("username", nil, .required),
        Option("rsa-public-key-path", nil, .required), Option("rsa-private-key-path", nil, .required), Option("authorized-users-path", nil, .required),
        Option("time-skew-threshold", nil, .required), Option("use-pkcs1-padding"), Option("fq-rate", nil, .required), Option("pacing-timer", nil, .required),
        Option("connect-timeout", nil, .required), Option("idle-timeout", nil, .required), Option("rcv-timeout", nil, .required), Option("snd-timeout", nil, .required),
        Option("gsro"), Option("debug", "d", .optional), Option("help", "h"),
        Option("threads", nil, .required), Option("batch", nil, .required),
        // Letters that iperf3 takes here only to say that it can't do that; `X`, which does nothing without SCTP; and `m`, which has no value.
        Option(nil, "A", .required), Option(nil, "C", .required), Option(nil, "L", .required), Option(nil, "X", .required), Option(nil, "m"),
    ]

    private var isServer: Bool?, isReverse: Bool?

    package init(_ arguments: some Sequence<String>) {
        var reader = CommandLineReader(Array(arguments), Self.known)
        while end == .complete, let item = reader.next() {
            switch item {
            case let .option(option, value): add(option, value)
            case let .unreadable(message): end = .unreadable(message)
            // (iperf3 doesn't look at what isn't one.)
            case .operand: break
            }
        }
    }

    /// Takes an option in: as it is, or under the one name that the parser knows for several.
    private mutating func add(_ option: Option, _ value: String?) {
        guard let name = option.name else {
            if option.letter == "m" { end = .unreadable(nil) } else if option.letter != "X" { end = .failure(.notImplemented) }
            return
        }
        switch name {
        case "debug": options.append("--debug=\(value ?? "4")")
        case "timestamps": options.append("--timestamps=\(value ?? "%c ")")
        case "version": end = .version
        case "help": end = .help
        case "snd-timeout": end = .unreadable(nil)
        case "server", "client":
            guard isServer != (name == "client") else { return end = .failure(.clientAndServer) }
            isServer = name == "server"
            if let value { addHost("client", value) } else { options.append("--server") }
        case "reverse", "bidir":
            guard isReverse != (name == "bidir") else { return end = .failure(.reverseAndBidirectional) }
            isReverse = name == "reverse"
            options.append("--\(name)")
        case "bind": addHost("bind", value!)
        case "bandwidth": options.append("--bitrate=\(value!)")
        case "dscp": options.append("--tos=dscp:\(value!)")
        case "version4", "version6": options.append("--family=\(name.last!)")
        case "no-fq-socket-pacing":
            options += ["--no-fq-socket-pacing", "--fq-rate=0"]
            notices.append("Warning:  --no-fq-socket-pacing is deprecated")
        default: options.append(value.map { "--\(name)=\($0)" } ?? "--\(name)")
        }
    }

    /// `HOST%DEVICE` is a host and `--bind-dev`, except for an IPv6 address that's only good on one device: that's part of it.
    private mutating func addHost(_ name: String, _ text: String) {
        let parts = text.split(separator: "%")
        guard parts.count > 1, !Self.isLinkLocal(String(parts[0])) else { return options.append("--\(name)=\(text)") }
        options += ["--\(name)=\(parts[0])", "--bind-dev=\(parts[1])"]
    }

    private static func isLinkLocal(_ text: String) -> Bool {
        var address = in6_addr()
        // Unsafe: `inet_pton` reads the text and writes the address. Safe: a string comes with the zero after it, and the address is the type it writes.
        guard unsafe inet_pton(AF_INET6, text, &address) == 1 else { return false }
        return withUnsafeBytes(of: address) { bytes in unsafe bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 }
    }
}
