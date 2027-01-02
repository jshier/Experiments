import ArgumentParser
import ArgumentParserMacros
import Bytes
import SwurlCore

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
        return unsafe Self(value: text.commandLineBytes, order: count)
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
///
/// (Only the needed definitions with `@DirectParsing`: NativeArchives/ARCHITECTURE.md,
/// "The argument-parser branch".)
@DirectParsing
struct Swurl: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "swurl",
        abstract: "Transfer data to and from HTTP servers.",
        usage: "swurl [options...] <url>",
        discussion: "Options are curl's, --no- forms of the flags included. ~/.curlrc isn't read. Exit codes are curl's too (man curl, EXIT CODES)."
    )

    @Argument(help: "What to request.")
    var urls: [String] = []

    /// Every URL: `Arguments` writes those without `--url` with it. (These, `-o`, and `-T` don't reach the parser: `Arguments.lists(_:)`.)
    @Option(name: .customLong("url"), parsing: .unconditionalSingleValue, help: "What to request (the same as without --url), or @file: URLs, one on a line, each saved as by -O.")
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

    @Option(name: [.customShort("T"), .customLong("upload-file")], parsing: .unconditionalSingleValue, help: "A file to PUT; - is standard input.", completion: .file())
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

    @Flag(name: .customLong("basic"), help: "Send the name and password as they are (the default).")
    var basic = false

    @Flag(name: .customLong("digest"), help: "Prove the password with Digest instead of sending it.")
    var digest = false

    @Flag(name: .customLong("negotiate"), help: "Show who you are by the tickets of your Kerberos realm (SPNEGO).")
    var negotiate = false

    @Option(name: .customLong("delegation"), parsing: .unconditional, help: "Whether the server may act for you then: none (the default), policy, or always.")
    var delegation: String?

    @Option(name: .customLong("service-name"), parsing: .unconditional, help: "What the server is called in the realm (HTTP).")
    var serviceName: String?

    @Flag(name: .customLong("anyauth"), help: "Ask the server which authentication it takes, and use the best.")
    var anyAuthentication = false

    @Flag(name: [.customShort("n"), .customLong("netrc")], help: "Take names and passwords from $NETRC or ~/.netrc, before a URL's.")
    var netrc = false

    @Flag(name: .customLong("netrc-optional"), help: "The same, after a URL's, if there's such a file.")
    var netrcOptional = false

    @Option(name: .customLong("netrc-file"), parsing: .unconditional, help: "The file to take them from.", completion: .file())
    var netrcFile: String?

    @Option(name: [.customShort("b"), .customLong("cookie")], parsing: .unconditionalSingleValue,
            help: "Cookies to send ('a=b; c=d'), or a file to read them from.", completion: .file())
    var cookies: [String] = []

    @Option(name: .customLong("alt-svc"), parsing: .unconditionalSingleValue, help: "A file of where else servers can be asked, kept up to date.", completion: .file())
    var alternativeServices: [String] = []

    @Option(name: .customLong("hsts"), parsing: .unconditional, help: "A file of hosts only asked over TLS, kept up to date.", completion: .file())
    var hsts: String?

    @Option(name: [.customShort("c"), .customLong("cookie-jar")], parsing: .unconditional, help: "Write the cookies here at the end; - is standard output.", completion: .file())
    var cookieJar: String?

    @Flag(name: [.customShort("j"), .customLong("junk-session-cookies")], help: "Drop session cookies read from a file.")
    var junkSessionCookies = false

    @Option(name: [.customShort("r"), .customLong("range")], parsing: .unconditional, help: "The bytes wanted: 0-499, -500, 500-.")
    var range: String?

    @Option(name: [.customShort("C"), .customLong("continue-at")], parsing: .unconditional, help: "Resume at an offset; - finds it from the output file.")
    var continueAt: String?

    @Option(name: [.customShort("z"), .customLong("time-cond")], parsing: .unconditional,
            help: "Only what changed after this date, or after this file did; with a dash before it, only what didn't.")
    var timeCondition: String?

    @Option(name: .customLong("etag-compare"), parsing: .unconditional, help: "Only what no longer has the ETag in this file.", completion: .file())
    var etagCompare: String?

    @Option(name: .customLong("etag-save"), parsing: .unconditional, help: "Write the response's ETag here; - is standard output.", completion: .file())
    var etagSave: String?

    @Flag(name: .customLong("compressed"), help: "Ask for a compressed response, and decompress it.")
    var compressed = false

    @Flag(name: .customLong("tr-encoding"), help: "Ask for a response that's compressed for the way, and decompress it.")
    var transferCompressed = false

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

    /// curl's newer `-L`.
    @Flag(name: .customLong("follow"), help: "Follow redirects as their status codes say, -X or not.")
    var follow = false

    @Option(name: .customLong("proto"), parsing: .unconditional, help: "The schemes to allow: a list of names, with +, - or = before each.")
    var schemes: String?

    @Option(name: .customLong("proto-redir"), parsing: .unconditional, help: "The same, for redirects.")
    var redirectSchemes: String?

    @Option(name: .customLong("proto-default"), parsing: .unconditional, help: "The scheme of a URL without one.")
    var defaultScheme: String?

    @Flag(name: .customLong("disallow-username-in-url"), help: "Refuse URLs with a user name in them.")
    var disallowsUserName = false

    @Flag(name: .customLong("post301"), help: "Keep POST after a 301.")
    var post301 = false

    @Flag(name: .customLong("post302"), help: "Keep POST after a 302.")
    var post302 = false

    @Flag(name: .customLong("post303"), help: "Keep POST after a 303.")
    var post303 = false

    // MARK: Output

    @Option(name: [.customShort("o"), .customLong("output")], parsing: .unconditionalSingleValue,
            help: "Write the body here instead of to standard output, once for each URL.", completion: .file(), transform: Ordered.parse)
    var outputs: [Ordered] = []

    /// Never set: `Arguments` writes it as an `-o`, whose place among the others counts.
    @Flag(name: [.customShort("O"), .customLong("remote-name")], help: "Write the body to a file named as in the URL, once for each URL.")
    var remoteName = false

    /// The same.
    @Flag(name: .customLong("out-null"), help: "Check the body, and drop it, once for each URL.")
    var outNull = false

    /// The same.
    @Flag(name: [.customShort(":"), .customLong("next")], help: "What follows is another command, over the same connections.")
    var next = false

    @Flag(name: .customLong("remote-name-all"), help: "Use -O for every URL without an output.")
    var remoteNameAll = false

    @Flag(name: [.customShort("J"), .customLong("remote-header-name")], help: "With -O, use the file name the server gives.")
    var remoteHeaderName = false

    @Option(name: .customLong("output-dir"), parsing: .unconditional, help: "The folder for -o and -O.", completion: .directory)
    var outputDirectory: String?

    /// curl's, for the files SFTP and the like make: checked, and nothing more.
    @Option(name: .customLong("create-file-mode"), parsing: .unconditional, help: "The mode of files made on a server (not HTTP's).")
    var createFileMode: String?

    @Flag(name: .customLong("xattr"), help: "Note the URL and the type in the file's extended attributes.")
    var setsAttributes = false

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

    @Option(name: [.customShort("D"), .customLong("dump-header")], parsing: .unconditional, help: "Write the response's headers here; - is standard output, % standard error.", completion: .file())
    var dumpHeader: String?

    @Flag(name: .customLong("no-styled-output"), help: "No bold header names on a terminal.")
    var noStyledOutput = false

    @Flag(name: [.customShort("f"), .customLong("fail")], help: "Fail, showing nothing, when the status is 400 or more.")
    var fail = false

    @Flag(name: .customLong("fail-with-body"), help: "Fail when the status is 400 or more, after writing the body.")
    var failWithBody = false

    @Flag(name: [.customShort("Z"), .customLong("parallel")], help: "Make transfers side by side: many on an HTTP/2 connection, a connection for each otherwise.")
    var parallel = false

    @Option(name: .customLong("parallel-max"), parsing: .unconditional, help: ArgumentHelp("With -Z, so many at once: 1 to 65535, 50 unless told.", valueName: "num"))
    var parallelMax: Int?

    @Option(name: .customLong("parallel-max-host"), parsing: .unconditional, help: ArgumentHelp("With -Z, so many connections to a host at once.", valueName: "num"))
    var parallelMaxHost: Int?

    @Flag(name: .customLong("parallel-immediate"), help: "With -Z, connect rather than wait for a connection to share.")
    var parallelImmediate = false

    @Flag(name: .customLong("fail-early"), help: "Stop at the first URL that fails.")
    var failEarly = false

    @Option(name: [.customShort("w"), .customLong("write-out")], parsing: .unconditional, help: "What to print after each transfer (man curl), or @file.")
    var writeOut: String?

    @Flag(name: .customLong("raw"), help: "Leave the chunked coding in the body.")
    var raw = false

    @Flag(name: .customLong("http0.9"), help: "Accept an answer without a head: HTTP/0.9.")
    var http09 = false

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

    @Option(name: .customLong("trace"), parsing: .unconditional, help: ArgumentHelp("Write all that's sent and received here, as numbers and text; - is standard output, % standard error.", valueName: "file"), completion: .file())
    var trace: String?

    @Option(name: .customLong("trace-ascii"), parsing: .unconditional, help: ArgumentHelp("The same without the numbers.", valueName: "file"), completion: .file())
    var traceASCII: String?

    @Flag(name: .customLong("trace-time"), help: "With the time in front.")
    var traceTime = false

    @Flag(name: .customLong("trace-ids"), help: "With the transfer's and the connection's numbers in front.")
    var traceIDs = false

    @Option(name: .customLong("stderr"), parsing: .unconditional, help: "Write errors and progress here; - is standard output.", completion: .file())
    var standardError: String?

    /// (Not the parser's own `--version`, which says the number and nothing else.)
    @Flag(name: [.customShort("V"), .customLong("version")], help: "Show the version, and what this one speaks.")
    var showsVersion = false

    // MARK: The connection

    @Option(name: [.customShort("m"), .customLong("max-time")], parsing: .unconditional, help: "The most seconds a transfer may take.", transform: Seconds.parse)
    var maxTime: Seconds?

    @Option(name: .customLong("limit-rate"), parsing: .unconditional, help: "The most bytes a second, or with k, M, or G.", transform: ByteSize.parse)
    var rateLimit: ByteSize?

    @Option(name: [.customShort("Y"), .customLong("speed-limit")], parsing: .unconditional, help: "Give up below this many bytes a second for 30 seconds, or -y's.")
    var speedLimit: Int?

    @Option(name: [.customShort("y"), .customLong("speed-time")], parsing: .unconditional, help: "Give up after this many seconds below -Y's speed, or 1 byte a second.")
    var speedTime: Int?

    @Option(name: .customLong("rate"), parsing: .unconditional, help: "The most transfers started: 2/s, 5/m, 3/h, 1/d, or 5/15s.", transform: TransferRate.parse)
    var transferRate: TransferRate?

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

    @Option(name: .customLong("unix-socket"), parsing: .unconditional, help: "Connect through this socket.", completion: .file())
    var unixSocket: String?

    @Flag(name: .customLong("no-keepalive"), help: "Send no TCP keepalive probes.")
    var noKeepalive = false

    @Option(name: .customLong("keepalive-time"), parsing: .unconditional, help: "The idle seconds before a probe.")
    var keepaliveTime: Int?

    @Option(name: .customLong("keepalive-cnt"), parsing: .unconditional, help: "How many probes go unanswered before it ends.")
    var keepaliveCount: Int?

    @Option(name: .customLong("doh-url"), parsing: .unconditional, help: "Look names up by asking this https server (DNS over HTTPS).")
    var nameService: String?

    @Flag(name: .customLong("doh-insecure"), help: "As -k, for that server.")
    var trustsAnyNameService = false

    @Flag(name: .customLong("doh-cert-status"), help: "As --cert-status, for that server.")
    var asksNameServiceStatus = false

    @Option(name: .customLong("ip-tos"), parsing: .unconditional, help: "The type of service each packet asks for: a number to 255, or a name such as CS5 or LOWDELAY.")
    var trafficClass: String?

    @Flag(name: .customLong("haproxy-protocol"), help: "Say who's asking in a line before everything else (HAProxy's PROXY protocol, version 1).")
    var announces = false

    @Option(name: .customLong("haproxy-clientip"), parsing: .unconditional, help: "The same, with this address.")
    var announcedAddress: String?

    @Option(name: .customLong("interface"), parsing: .unconditional, help: "Connect from a network interface, address, or host name of this machine.")
    var interface: String?

    @Option(name: .customLong("local-port"), parsing: .unconditional, help: "Connect from a port, or one of a range (N-M).")
    var localPort: String?

    @Option(name: .customLong("happy-eyeballs-timeout-ms"), parsing: .unconditional, help: "The milliseconds IPv6 is tried alone.")
    var happyEyeballs: Int?

    @Option(name: [.customShort("x"), .customLong("proxy")], parsing: .unconditional, help: "A proxy: [scheme://][user:password@]host[:port], the scheme http, https, socks4, socks4a, socks5, or socks5h.")
    var proxy: String?

    @Option(name: .customLong("preproxy"), parsing: .unconditional, help: "A SOCKS proxy to reach the other proxy through.")
    var preproxy: String?

    @Option(name: .customLong("proxy-header"), parsing: .unconditionalSingleValue, help: "As -H, for the proxy.")
    var proxyHeaders: [String] = []

    @Flag(name: [.customShort("p"), .customLong("proxytunnel")], help: "Ask the proxy for a tunnel to http servers too.")
    var proxyTunnel = false

    @Flag(name: .customLong("suppress-connect-headers"), help: "Don't show the head a proxy answers CONNECT with.")
    var suppressConnectHeaders = false

    @Option(name: [.customShort("U"), .customLong("proxy-user")], parsing: .unconditional, help: "The proxy's user name and password.")
    var proxyUser: String?

    @Flag(name: .customLong("proxy-basic"), help: "As --basic, for the proxy.")
    var proxyBasic = false

    @Option(name: .customLong("aws-sigv4"), parsing: .unconditional, help: "Sign the request with AWS's Signature Version 4: PROVIDER[:PROVIDER[:REGION[:SERVICE]]].")
    var signing: String?

    @Flag(name: .customLong("proxy-digest"), help: "As --digest, for the proxy.")
    var proxyDigest = false

    @Flag(name: .customLong("proxy-negotiate"), help: "As --negotiate, for the proxy.")
    var proxyNegotiate = false

    @Option(name: .customLong("proxy-service-name"), parsing: .unconditional, help: "As --service-name, for the proxy.")
    var proxyServiceName: String?

    @Flag(name: .customLong("proxy-anyauth"), help: "As --anyauth, for the proxy.")
    var proxyAnyAuthentication = false

    @Flag(name: .customLong("socks5-basic"), help: "Give a SOCKS5 proxy the user name and password (what's always done).")
    var socks5Basic = false

    @Flag(name: .customLong("proxy-tlsv1"), help: "TLS 1.2 or later with an https proxy (the default).")
    var proxyTLS1 = false

    @Flag(name: .customLong("proxy-http2"), help: "Offer an https proxy HTTP/2, for tunnels and for http servers.")
    var proxyHTTP2 = false

    @Flag(name: .customLong("proxy-insecure"), help: "As -k, for an https proxy.")
    var proxyInsecure = false

    @Option(name: .customLong("proxy-cacert"), parsing: .unconditional, help: "As --cacert, for an https proxy.")
    var proxyCACertificates: String?

    @Option(name: .customLong("proxy-capath"), parsing: .unconditional, help: "As --capath, for an https proxy.")
    var proxyCADirectory: String?

    @Flag(name: .customLong("proxy-ca-native"), help: "As --ca-native, for an https proxy.")
    var proxyCANative = false

    @Option(name: .customLong("proxy-crlfile"), parsing: .unconditional, help: "As --crlfile, for an https proxy (--crlfile's, unless given).")
    var proxyRevocationLists: String?

    @Option(name: .customLong("proxy-pinnedpubkey"), parsing: .unconditional, help: "As --pinnedpubkey, for an https proxy.")
    var proxyPinnedKey: String?

    @Option(name: .customLong("proxy-cert"), parsing: .unconditional, help: "As --cert, for an https proxy.")
    var proxyCertificate: String?

    @Option(name: .customLong("proxy-cert-type"), parsing: .unconditional, help: "As --cert-type, for an https proxy.")
    var proxyCertificateType: String?

    @Option(name: .customLong("proxy-key"), parsing: .unconditional, help: "As --key, for an https proxy.")
    var proxyPrivateKey: String?

    @Option(name: .customLong("proxy-key-type"), parsing: .unconditional, help: "As --key-type, for an https proxy.")
    var proxyPrivateKeyType: String?

    @Option(name: .customLong("proxy-pass"), parsing: .unconditional, help: "As --pass, for an https proxy.")
    var proxyKeyPassword: String?

    @Option(name: .customLong("proxy-ciphers"), parsing: .unconditional, help: "As --ciphers, for an https proxy.")
    var proxyCiphers: String?

    @Option(name: .customLong("proxy-tls13-ciphers"), parsing: .unconditional, help: "As --tls13-ciphers, for an https proxy.")
    var proxyCipherSuites: String?

    @Option(name: .customLong("noproxy"), parsing: .unconditional, help: "Hosts to connect to without the proxy, separated by commas.")
    var noProxy: String?

    // MARK: TLS

    @Flag(name: [.customShort("k"), .customLong("insecure")], help: "Don't check the server's certificate.")
    var insecure = false

    @Option(name: .customLong("cacert"), parsing: .unconditional, help: "The trusted roots, a PEM file (macOS's own unless given).", completion: .file())
    var caCertificates: String?

    @Option(name: .customLong("capath"), parsing: .unconditional, help: "A folder of trusted roots, prepared with openssl rehash.", completion: .directory)
    var caDirectory: String?

    @Option(name: .customLong("crlfile"), parsing: .unconditional, help: "Check that no certificate is revoked, by the lists in this PEM file: one from every issuer.", completion: .file())
    var revocationLists: String?

    @Option(name: [.customShort("E"), .customLong("cert")], parsing: .unconditional, help: "The client's certificate, a file, and :password for its key.", completion: .file())
    var certificate: String?

    @Option(name: .customLong("cert-type"), parsing: .unconditional, help: "The certificate file's type: PEM (the default), DER, or P12.")
    var certificateType: String?

    @Option(name: .customLong("key"), parsing: .unconditional, help: "The certificate's private key, a file; without it, it's in the certificate's.", completion: .file())
    var privateKey: String?

    @Option(name: .customLong("ciphers"), parsing: .unconditional, help: ArgumentHelp("TLS 1.2's ciphers to offer, as OpenSSL lists them.", valueName: "list"))
    var ciphers: String?

    @Option(name: .customLong("tls13-ciphers"), parsing: .unconditional, help: ArgumentHelp("TLS 1.3's cipher suites to offer, colons between them.", valueName: "list"))
    var cipherSuites: String?

    @Option(name: .customLong("curves"), parsing: .unconditional, help: ArgumentHelp("The key exchange groups to offer, colons between them.", valueName: "list"))
    var curves: String?

    @Option(name: .customLong("sigalgs"), parsing: .unconditional, help: ArgumentHelp("The signature algorithms to offer, colons between them.", valueName: "list"))
    var signatures: String?

    @Option(name: .customLong("key-type"), parsing: .unconditional, help: "The key file's type: PEM (the default) or DER.")
    var privateKeyType: String?

    @Option(name: .customLong("pass"), parsing: .unconditional, help: "The key's password.")
    var keyPassword: String?

    @Flag(name: .customLong("cert-status"), help: "The server must send word from its certificate's issuer that it's good (OCSP stapling).")
    var asksStatus = false

    @Flag(name: .customLong("ca-native"), help: "Ask macOS about a server the named roots don't vouch for, as when none are named.")
    var caNative = false

    @Option(name: .customLong("pinnedpubkey"), parsing: .unconditional, help: "The server's key must be this one: a file, or sha256//hash[;sha256//hash]...")
    var pinnedKey: String?

    @Flag(name: .customLong("no-alpn"), help: "Don't agree on the protocol while securing the connection.")
    var noALPN = false

    @Flag(name: .customLong("no-sessionid"), help: "Begin every TLS session anew, not with what an earlier connection to the server left.")
    var noSessions = false

    @Flag(name: .customLong("tls-earlydata"), help: ArgumentHelp("Send a request along with the handshake of a TLS 1.3 session gone on with, where the server takes it.", discussion: "It saves a round trip, but whoever records it can send it again: only GET, HEAD, and OPTIONS go this way, without a body."))
    var earlyData = false

    enum OldestTLS {
        case tls1_0, tls1_1, tls1_2, tls1_3

        var version: SecureVersion {
            switch self {
            case .tls1_0: .tls1_0
            case .tls1_1: .tls1_1
            case .tls1_2: .tls1_2
            case .tls1_3: .tls1_3
            }
        }
    }

    // Of these the last one given counts, as with HTTP's versions. (The versions before 1.2 are never used: swurl doesn't have them.)

    @Flag(name: [.customShort("1"), .customLong("tlsv1"), .customLong("tlsv1.0")], help: "TLS 1.2 or later: swurl has none before that.")
    var tls1_0 = false

    @Flag(name: .customLong("tlsv1.1"), help: "The same.")
    var tls1_1 = false

    @Flag(name: .customLong("tlsv1.2"), help: "TLS 1.2 or later (the default).")
    var tls1_2 = false

    @Flag(name: .customLong("tlsv1.3"), help: "TLS 1.3 or later.")
    var tls1_3 = false

    var oldestTLS: OldestTLS? { tls1_3 ? .tls1_3 : tls1_2 ? .tls1_2 : tls1_1 ? .tls1_1 : tls1_0 ? .tls1_0 : nil }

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

    // (These two are used up before the parser: `ArgumentReader`.)
    @Option(name: [.customShort("K"), .customLong("config")], parsing: .unconditional, help: "Read options from this file, one on a line; - is standard input.", completion: .file())
    var configuration: String?

    @Option(name: .customLong("variable"), parsing: .unconditional, help: "Set name=text, name@file or %NAME, for {{name}} in the value of any --expand-OPTION.")
    var variable: String?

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
            guard let digit = byte.asciiDigitValue else { throw ValidationError("expected a proper numerical parameter") }
            digits += 1
            if inFraction {
                scale /= 10
                fraction += UInt64(digit) * scale
            } else {
                whole = whole * 10 + UInt64(digit)
                // Centuries: enough, and no overflow below.
                guard whole < 1 << 33 else { throw ValidationError("expected a proper numerical parameter") }
            }
        }
        guard digits > 0 else { throw ValidationError("expected a proper numerical parameter") }
        return Self(nanoseconds: whole * 1_000_000_000 + fraction)
    }
}

/// `--rate`: a number of transfers in a time.
struct TransferRate: Sendable {
    /// Between two starts, in nanoseconds.
    var interval: UInt64

    @Sendable static func parse(_ text: String) throws -> Self {
        let parts = text.utf8.split(separator: UInt8(ascii: "/"), maxSplits: 1, omittingEmptySubsequences: false)
        guard let count = Int(Substring(parts[0])), parts[0].first != UInt8(ascii: "+"), count >= 0 else { throw ValidationError("expected a proper numerical parameter") }
        var unit = 3600 * 1000, units = 1
        if parts.count > 1 {
            let digits = parts[1].prefix(while: \.isASCIIDigit)
            if !digits.isEmpty {
                guard let number = Int(Substring(digits)), number < 1 << 32 else { throw ValidationError("too large number") }
                units = number
            }
            switch String(Substring(parts[1].dropFirst(digits.count))) {
            case "s": unit = 1000
            case "m": unit = 60 * 1000
            case "h": break
            case "d": unit = 86400 * 1000
            default: throw ValidationError("unsupported --rate unit")
            }
        }
        guard count > 0 else { throw ValidationError("is badly used here") }
        // (In milliseconds, as curl: more than a thousand a second is less than one.)
        let milliseconds = unit * units / count
        guard milliseconds > 0 else { throw ValidationError("too large number") }
        // (Added to the time later: a century is as good as any.)
        return Self(interval: UInt64(Swift.min(milliseconds, 100 * 366 * 86400 * 1000)) * 1_000_000)
    }
}

/// A size: bytes, or with a unit of 1024 (`k`, `M`, `G`, `T`, `P`).
struct ByteSize: Sendable {
    var byteCount: Int

    @Sendable static func parse(_ text: String) throws -> Self {
        // Digits, a fraction in thousandths, a unit.
        var value = 0, thousandths = 0, scale = 1000, digits = 0, inFraction = false, shift = 0, isEnded = false
        for byte in text.utf8 {
            guard !isEnded else { throw ValidationError("is badly used here") }
            if let digit = byte.asciiDigitValue {
                digits += 1
                if inFraction {
                    scale /= 10
                    thousandths += Int(digit) * scale
                    continue
                }
                let (product, overflow) = value.multipliedReportingOverflow(by: 10)
                guard !overflow, product <= .max - 9 else { throw ValidationError("too large number") }
                value = product + Int(digit)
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
            default: throw ValidationError(digits > 0 ? "is badly used here" : "expected a proper numerical parameter")
            }
        }
        guard digits > 0, !inFraction || scale < 1000 else { throw ValidationError("expected a proper numerical parameter") }
        guard value < Int.max >> shift else { throw ValidationError("too large number") }
        return Self(byteCount: value << shift + thousandths << shift / 1000)
    }
}
