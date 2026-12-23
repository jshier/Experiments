import ArgumentParser
import ArgumentParserMacros

/// A repeatable option's value and its place among those of other options: `-d a --data-urlencode b -d c` is one body, in that
/// order, though each kind is collected on its own.
struct Ordered: Sendable {
    var value: [UInt8]
    var order: Int

    /// Values are numbered as the parser converts them, which it does from left to right, on one thread.
    private nonisolated(unsafe) static var count = 0

    @Sendable static func parse(_ text: String) -> Self {
        // Unsafe: a global counter. Safe: only the parser runs this, on the main thread, before anything else does.
        unsafe count += 1
        return unsafe Self(value: [UInt8](text.utf8), order: count)
    }
}

/// curl's command line, as far as swurl goes: the same names, the same meanings.
///
/// Options swurl doesn't have are refused, not ignored. Values are taken as they come, a leading dash included
/// (`parsing: .unconditional`), and flags have `--no-` forms, both as curl's do.
///
/// Names are written plainly: neither `allowingJoined` nor `inversion`, and no `EnumerableFlag`. The parser then makes only the
/// definitions the command line names; otherwise it makes every one of them at every launch (RESULTS.md, "Launching").
/// `Arguments` sees to joined values, `--no-`, and which of several versions counts; a flag that's on unless told otherwise is
/// declared by its `--no-` form.
@DirectParsing
struct Swurl: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "swurl",
        abstract: "Transfer data to and from HTTP servers.",
        usage: "swurl [options...] <url>",
        discussion: "Options are curl's, --no- forms of the flags included. ~/.curlrc isn't read. Exit codes are curl's too (man curl, EXIT CODES).",
        version: SwurlTool.version
    )

    @Argument(help: "What to request.")
    var urls: [String] = []

    /// Every URL: `Arguments` writes those without `--url` with it.
    @Option(name: .customLong("url"), parsing: .unconditionalSingleValue, help: "What to request (the same as without --url).")
    var allURLs: [String] = []

    // MARK: The request

    @Option(name: [.customShort("X"), .customLong("request")], parsing: .unconditional, help: "The method.")
    var request: String?

    @Option(name: [.customShort("H"), .customLong("header")], parsing: .unconditionalSingleValue,
            help: "A header to send: 'Name: value', 'Name:' to leave one out, 'Name;' for an empty one, or @file.")
    var headers: [String] = []

    @Option(name: [.customShort("d"), .customLong("data"), .customLong("data-ascii")], parsing: .unconditionalSingleValue,
            help: "Data to POST, or @file (its line ends are dropped).", transform: Ordered.parse)
    var data: [Ordered] = []

    @Option(name: .customLong("data-raw"), parsing: .unconditionalSingleValue, help: "Data to POST, @ having no meaning.", transform: Ordered.parse)
    var dataRaw: [Ordered] = []

    @Option(name: .customLong("data-binary"), parsing: .unconditionalSingleValue, help: "Data to POST as it is, or @file.", transform: Ordered.parse)
    var dataBinary: [Ordered] = []

    @Option(name: .customLong("data-urlencode"), parsing: .unconditionalSingleValue,
            help: "Data to POST, percent-encoded: content, =content, name=content, @file, or name@file.", transform: Ordered.parse)
    var dataURLEncode: [Ordered] = []

    @Option(name: .customLong("json"), parsing: .unconditionalSingleValue, help: "JSON to POST, or @file, with the headers for it.", transform: Ordered.parse)
    var json: [Ordered] = []

    @Option(name: [.customShort("F"), .customLong("form")], parsing: .unconditionalSingleValue,
            help: "A form field to POST: name=value, name=@file, or name=<file, with ;type= and ;filename=.", transform: Ordered.parse)
    var forms: [Ordered] = []

    @Option(name: .customLong("form-string"), parsing: .unconditionalSingleValue, help: "A form field, its value taken as it is.", transform: Ordered.parse)
    var formStrings: [Ordered] = []

    @Flag(name: .customLong("form-escape"), help: "Escape quotes in form fields' names with backslashes.")
    var formEscape = false

    @Option(name: .customLong("url-query"), parsing: .unconditionalSingleValue, help: "Data to add to the URL's query, as --data-urlencode takes it.")
    var urlQuery: [String] = []

    @Flag(name: [.customShort("G"), .customLong("get")], help: "Put the data in the URL's query and use GET.")
    var get = false

    @Flag(name: [.customShort("I"), .customLong("head")], help: "Request the headers only.")
    var head = false

    @Option(name: [.customShort("T"), .customLong("upload-file")], parsing: .unconditionalSingleValue, help: "A file to PUT; - is standard input.")
    var uploads: [String] = []

    @Option(name: [.customShort("A"), .customLong("user-agent")], parsing: .unconditional, help: "The User-Agent; empty sends none.")
    var userAgent: String?

    @Option(name: [.customShort("e"), .customLong("referer")], parsing: .unconditional,
            help: "The Referer; ';auto' at its end follows redirects.")
    var referer: String?

    @Option(name: [.customShort("u"), .customLong("user")], parsing: .unconditional, help: "The user name and password: user:password.")
    var user: String?

    @Option(name: .customLong("oauth2-bearer"), parsing: .unconditional, help: "A bearer token.")
    var bearer: String?

    @Flag(name: .customLong("no-basic"), help: "Don't use Basic authentication (accepted: it's the only kind here).")
    var noBasic = false

    @Option(name: [.customShort("b"), .customLong("cookie")], parsing: .unconditionalSingleValue,
            help: "Cookies to send ('a=b; c=d'), or a file to read them from.")
    var cookies: [String] = []

    @Option(name: [.customShort("c"), .customLong("cookie-jar")], parsing: .unconditional, help: "Write the cookies here at the end; - is standard output.")
    var cookieJar: String?

    @Flag(name: [.customShort("j"), .customLong("junk-session-cookies")], help: "Drop session cookies read from a file.")
    var junkSessionCookies = false

    @Option(name: [.customShort("r"), .customLong("range")], parsing: .unconditional, help: "The bytes wanted: 0-499, -500, 500-.")
    var range: String?

    @Option(name: [.customShort("C"), .customLong("continue-at")], parsing: .unconditional, help: "Resume at an offset; - finds it from the output file.")
    var continueAt: String?

    @Flag(name: .customLong("compressed"), help: "Ask for a compressed response, and decompress it.")
    var compressed = false

    enum Version { case http1_0, http1_1, http2, priorKnowledge, http3, http3Only }

    // The last one given counts: `Arguments` takes back the others. (An `EnumerableFlag`'s default is described by reflection at every
    // launch: 0.9 M instructions.)

    @Flag(name: [.customShort("0"), .customLong("http1.0")], help: "Use HTTP/1.0.")
    var http1_0 = false

    @Flag(name: .customLong("http1.1"), help: "Use HTTP/1.1.")
    var http1_1 = false

    @Flag(name: .customLong("http2"), help: "Use HTTP/2 with https servers that have it (the default); HTTP/1.1 with http ones.")
    var http2 = false

    @Flag(name: .customLong("http2-prior-knowledge"), help: "Use HTTP/2 with http servers too, without asking.")
    var http2PriorKnowledge = false

    @Flag(name: .customLong("http3"), help: "Use HTTP/3 with https servers that answer over QUIC, and HTTP/2 or 1.1 with others.")
    var http3 = false

    @Flag(name: .customLong("http3-only"), help: "Use HTTP/3, or fail.")
    var http3Only = false

    var version: Version {
        http1_0 ? .http1_0 : http1_1 ? .http1_1 : http2PriorKnowledge ? .priorKnowledge : http3 ? .http3 : http3Only ? .http3Only : .http2
    }

    @Option(name: .customLong("request-target"), parsing: .unconditional, help: "Send this instead of the URL's path and query.")
    var requestTarget: String?

    @Flag(name: .customLong("path-as-is"), help: "Leave /../ and /./ in the URL's path.")
    var pathAsIs = false

    @Option(name: .customLong("expect100-timeout"), parsing: .unconditional, help: "How many seconds to wait for 100 (Continue).", transform: Seconds.parse)
    var expectTimeout: Seconds?

    @Flag(name: [.customShort("g"), .customLong("globoff")], help: "Take {} and [] in URLs as they are.")
    var globOff = false

    // MARK: Redirects

    @Flag(name: [.customShort("L"), .customLong("location")], help: "Follow redirects.")
    var location = false

    @Flag(name: .customLong("location-trusted"), help: "Follow redirects, sending credentials wherever they lead.")
    var locationTrusted = false

    @Option(name: .customLong("max-redirs"), parsing: .unconditional, help: "The most redirects followed (50); -1 for no limit.")
    var maxRedirects: Int?

    @Flag(name: .customLong("post301"), help: "Keep POST after a 301.")
    var post301 = false

    @Flag(name: .customLong("post302"), help: "Keep POST after a 302.")
    var post302 = false

    @Flag(name: .customLong("post303"), help: "Keep POST after a 303.")
    var post303 = false

    // MARK: Output

    @Option(name: [.customShort("o"), .customLong("output")], parsing: .unconditionalSingleValue,
            help: "Write the body here instead of to standard output, once for each URL.", transform: Ordered.parse)
    var outputs: [Ordered] = []

    /// Never set: `Arguments` writes it as an `-o`, whose place among the others counts.
    @Flag(name: [.customShort("O"), .customLong("remote-name")], help: "Write the body to a file named as in the URL, once for each URL.")
    var remoteName = false

    @Flag(name: .customLong("remote-name-all"), help: "Use -O for every URL without an output.")
    var remoteNameAll = false

    @Flag(name: [.customShort("J"), .customLong("remote-header-name")], help: "With -O, use the file name the server gives.")
    var remoteHeaderName = false

    @Option(name: .customLong("output-dir"), parsing: .unconditional, help: "The folder for -o and -O.")
    var outputDirectory: String?

    @Flag(name: .customLong("create-dirs"), help: "Make the folders the output needs.")
    var createDirectories = false

    @Flag(name: .customLong("clobber"), help: "Overwrite existing files, whoever named them.")
    var clobber = false

    @Flag(name: .customLong("no-clobber"), help: "Number new files instead of overwriting existing ones.")
    var noClobber = false

    @Flag(name: .customLong("skip-existing"), help: "Don't request what's already there.")
    var skipExisting = false

    @Flag(name: .customLong("remove-on-error"), help: "Remove the output file of a failed transfer.")
    var removeOnError = false

    @Flag(name: [.customShort("R"), .customLong("remote-time")], help: "Give the output file the server's modification time.")
    var remoteTime = false

    @Flag(name: [.customShort("i"), .customLong("show-headers")], help: "Show the response's headers before its body (or --include).")
    var showHeaders = false

    @Option(name: [.customShort("D"), .customLong("dump-header")], parsing: .unconditional, help: "Write the response's headers here; - is standard output, % standard error.")
    var dumpHeader: String?

    @Flag(name: .customLong("no-styled-output"), help: "No bold header names on a terminal.")
    var noStyledOutput = false

    @Flag(name: [.customShort("f"), .customLong("fail")], help: "Fail, showing nothing, when the status is 400 or more.")
    var fail = false

    @Flag(name: .customLong("fail-with-body"), help: "Fail when the status is 400 or more, after writing the body.")
    var failWithBody = false

    @Flag(name: .customLong("fail-early"), help: "Stop at the first URL that fails.")
    var failEarly = false

    @Option(name: [.customShort("w"), .customLong("write-out")], parsing: .unconditional, help: "What to print after each transfer (man curl), or @file.")
    var writeOut: String?

    @Flag(name: .customLong("raw"), help: "Leave the chunked coding in the body.")
    var raw = false

    @Flag(name: .customLong("ignore-content-length"), help: "Read until the connection closes.")
    var ignoreContentLength = false

    @Option(name: .customLong("max-filesize"), parsing: .unconditional, help: "The largest body accepted: bytes, or with k, M, or G.", transform: ByteSize.parse)
    var maxFileSize: ByteSize?

    // MARK: Messages

    @Flag(name: [.customShort("s"), .customLong("silent")], help: "No progress meter and no errors.")
    var silent = false

    @Flag(name: [.customShort("S"), .customLong("show-error")], help: "Errors even with -s.")
    var showError = false

    @Flag(name: .customLong("no-progress-meter"), help: "No progress meter, but errors and warnings.")
    var noProgressMeter = false

    @Flag(name: [.customShort("#"), .customLong("progress-bar")], help: "Progress as a bar.")
    var progressBar = false

    @Flag(name: [.customShort("v"), .customLong("verbose")], help: "Show the connection, and the headers both ways.")
    var verbose = false

    @Option(name: .customLong("stderr"), parsing: .unconditional, help: "Write errors and progress here; - is standard output.")
    var standardError: String?

    @Flag(name: [.customShort("V"), .customLong("show-version")], help: ArgumentHelp("The version.", visibility: .hidden))
    var showsVersion = false

    // MARK: The connection

    @Option(name: [.customShort("m"), .customLong("max-time")], parsing: .unconditional, help: "The most seconds a transfer may take.", transform: Seconds.parse)
    var maxTime: Seconds?

    @Option(name: .customLong("connect-timeout"), parsing: .unconditional, help: "The most seconds connecting may take.", transform: Seconds.parse)
    var connectTimeout: Seconds?

    @Flag(name: [.customShort("4"), .customLong("ipv4")], help: "IPv4 addresses only.")
    var ipv4 = false

    @Flag(name: [.customShort("6"), .customLong("ipv6")], help: "IPv6 addresses only.")
    var ipv6 = false

    @Option(name: .customLong("resolve"), parsing: .unconditionalSingleValue, help: "Use these addresses: host:port:address[,address]...")
    var resolve: [String] = []

    @Option(name: .customLong("connect-to"), parsing: .unconditionalSingleValue, help: "Connect elsewhere: host:port:other:port.")
    var connectTo: [String] = []

    @Option(name: .customLong("unix-socket"), parsing: .unconditional, help: "Connect through this socket.")
    var unixSocket: String?

    @Flag(name: .customLong("no-keepalive"), help: "Send no TCP keepalive probes.")
    var noKeepalive = false

    @Option(name: .customLong("keepalive-time"), parsing: .unconditional, help: "The idle seconds before a probe.")
    var keepaliveTime: Int?

    @Option(name: .customLong("happy-eyeballs-timeout-ms"), parsing: .unconditional, help: "The milliseconds IPv6 is tried alone.")
    var happyEyeballs: Int?

    @Option(name: [.customShort("x"), .customLong("proxy")], parsing: .unconditional, help: "An HTTP proxy: [http://][user:password@]host[:port].")
    var proxy: String?

    @Option(name: [.customShort("U"), .customLong("proxy-user")], parsing: .unconditional, help: "The proxy's user name and password.")
    var proxyUser: String?

    @Option(name: .customLong("noproxy"), parsing: .unconditional, help: "Hosts to connect to without the proxy, separated by commas.")
    var noProxy: String?

    // MARK: TLS

    @Flag(name: [.customShort("k"), .customLong("insecure")], help: "Don't check the server's certificate.")
    var insecure = false

    @Option(name: .customLong("cacert"), parsing: .unconditional, help: "The trusted roots, a PEM file (/etc/ssl/cert.pem).")
    var caCertificates: String?

    @Flag(name: .customLong("no-alpn"), help: "Don't agree on the protocol while securing the connection.")
    var noALPN = false

    enum OldestTLS { case tls1_2, tls1_3 }

    // Of these two the last one given counts, as with HTTP's versions.

    @Flag(name: .customLong("tlsv1.2"), help: "TLS 1.2 or later (the default).")
    var tls1_2 = false

    @Flag(name: .customLong("tlsv1.3"), help: "TLS 1.3 or later.")
    var tls1_3 = false

    var oldestTLS: OldestTLS? { tls1_3 ? .tls1_3 : tls1_2 ? .tls1_2 : nil }

    @Option(name: .customLong("tls-max"), parsing: .unconditional, help: "The newest version of TLS used: 1.2, 1.3, or default.")
    var newestTLS: String?

    // MARK: Retries

    @Option(name: .customLong("retry"), parsing: .unconditional, help: "How often to try again after a passing problem.")
    var retry: Int?

    @Option(name: .customLong("retry-delay"), parsing: .unconditional, help: "The seconds between tries (1, then twice as long each time).", transform: Seconds.parse)
    var retryDelay: Seconds?

    @Option(name: .customLong("retry-max-time"), parsing: .unconditional, help: "Try again only this many seconds.", transform: Seconds.parse)
    var retryMaxTime: Seconds?

    @Flag(name: .customLong("retry-connrefused"), help: "Try again when the connection is refused, too.")
    var retryRefused = false

    @Flag(name: .customLong("retry-all-errors"), help: "Try again after any error.")
    var retryAllErrors = false

    // MARK: Accepted, with nothing to do

    @Flag(name: [.customShort("N"), .customLong("no-buffer")], help: "Write the output as it comes (always so here).")
    var noBuffer = false

    @Flag(name: [.customShort("q"), .customLong("disable")], help: "Don't read ~/.curlrc (never read here).")
    var disableConfiguration = false

    @Flag(name: .customLong("no-tcp-nodelay"), help: "Hold small segments back (never so here).")
    var noTCPNoDelay = false
}

/// A number of seconds, with a fraction if wanted, in nanoseconds.
struct Seconds: Sendable {
    var nanoseconds: UInt64

    @Sendable static func parse(_ text: String) throws -> Self {
        var whole: UInt64 = 0, fraction: UInt64 = 0, scale: UInt64 = 1_000_000_000
        var digits = 0, inFraction = false
        for byte in text.utf8 {
            if byte == UInt8(ascii: "."), !inFraction { inFraction = true; continue }
            guard byte &- 0x30 < 10 else { throw ValidationError("expected a proper numerical parameter") }
            digits += 1
            if inFraction {
                scale /= 10
                fraction += UInt64(byte &- 0x30) * scale
            } else {
                whole = whole * 10 + UInt64(byte &- 0x30)
                // Centuries: enough, and no overflow below.
                guard whole < 1 << 33 else { throw ValidationError("expected a proper numerical parameter") }
            }
        }
        guard digits > 0 else { throw ValidationError("expected a proper numerical parameter") }
        return Self(nanoseconds: whole * 1_000_000_000 + fraction)
    }
}

/// A size: bytes, or with a unit of 1024 (`k`, `M`, `G`, `T`, `P`).
struct ByteSize: Sendable {
    var byteCount: Int

    @Sendable static func parse(_ text: String) throws -> Self {
        // Digits, a fraction in thousandths, a unit.
        var value = 0, thousandths = 0, scale = 1000, digits = 0, inFraction = false, shift = 0, isEnded = false
        for byte in text.utf8 {
            guard !isEnded else { throw ValidationError("expected a proper numerical parameter") }
            if byte &- 0x30 < 10 {
                digits += 1
                if inFraction {
                    scale /= 10
                    thousandths += Int(byte &- 0x30) * scale
                    continue
                }
                let (product, overflow) = value.multipliedReportingOverflow(by: 10)
                guard !overflow, product <= .max - 9 else { throw ValidationError("too large number") }
                value = product + Int(byte &- 0x30)
                continue
            }
            if byte == UInt8(ascii: "."), !inFraction, digits > 0 {
                inFraction = true
                continue
            }
            isEnded = true
            switch byte | 0x20 {
            case UInt8(ascii: "b"): shift = 0
            case UInt8(ascii: "k"): shift = 10
            case UInt8(ascii: "m"): shift = 20
            case UInt8(ascii: "g"): shift = 30
            case UInt8(ascii: "t"): shift = 40
            case UInt8(ascii: "p"): shift = 50
            default: throw ValidationError("expected a proper numerical parameter")
            }
        }
        guard digits > 0 else { throw ValidationError("expected a proper numerical parameter") }
        guard value < Int.max >> shift else { throw ValidationError("too large number") }
        return Self(byteCount: value << shift + thousandths << shift / 1000)
    }
}
