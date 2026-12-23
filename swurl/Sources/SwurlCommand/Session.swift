import Bytes
import Darwin
import HTTPBytes
import SwurlCore

/// One run of the command: its URLs, one after the other, over the connections they share.
///
/// A class, for the compiler: as a `~Copyable` structure, its options (85 properties, each a wrapper) kept the move checker busy for
/// minutes (Swift 6.4.4).
final class Session {
    private let options: Swurl
    private let messages: Messages
    private var client = Client()
    private var transfer = TransferOptions()
    private var format: [UInt8]?
    private var headerDescriptor: Int32 = -1
    /// What `-G` and `--url-query` add to every URL.
    private var query: [UInt8] = []
    /// A terminal takes the body when there's no `-o`; `nil` until asked.
    private var standardOutputIsTerminal: Bool?

    init(_ options: Swurl, _ messages: Messages) throws(TransferError) {
        self.options = options
        self.messages = messages
        try checkCombinations()
        try prepareRequest()
        try prepareConnection()
        if let writeOut = options.writeOut {
            var bytes = [UInt8](writeOut.utf8)
            if bytes.first == UInt8(ascii: "@") {
                guard let read = contents(of: Array(bytes.dropFirst())) else { throw unreadable("-w", String(writeOut.dropFirst())) }
                // One line, however it's written.
                bytes = read.filter { $0 != 0x0A && $0 != 0x0D && $0 != 0 }
            }
            format = bytes
        }
        if let path = options.dumpHeader {
            switch path {
            case "-": headerDescriptor = STDOUT_FILENO
            case "%": headerDescriptor = STDERR_FILENO
            default:
                let bytes = [UInt8](path.utf8)
                if options.createDirectories, !createDirectories(of: bytes) { throw TransferError(.writeError, "Failed to open \(path)") }
                headerDescriptor = openFile(bytes, O_WRONLY | O_CREAT | O_TRUNC)
                guard headerDescriptor >= 0 else {
                    messages.error("Failed to open \(path)")
                    throw TransferError(.writeError, "Failed writing received data to disk/application")
                }
            }
        }
    }

    /// A command line that can't be: exit code 2.
    private static func usage(_ message: String) -> TransferError { TransferError(.failedInitialization, message) }

    /// What can't go together, in curl's words.
    private func checkCombinations() throws(TransferError) {
        guard options.continueAt != nil else { return }
        if options.range != nil { throw Self.usage("--continue-at is mutually exclusive with --range") }
        if options.removeOnError { throw Self.usage("--continue-at is mutually exclusive with --remove-on-error") }
        if options.noClobber { throw Self.usage("--continue-at is mutually exclusive with --no-clobber") }
        if options.remoteHeaderName { throw Self.usage("--continue-at and --remote-header-name cannot be combined") }
    }

    // MARK: What stays the same for every URL

    private func prepareRequest() throws(TransferError) {
        transfer.keepsPath = options.pathAsIs
        transfer.keepsFraming = options.raw
        transfer.ignoresLength = options.ignoreContentLength
        if let size = options.maxFileSize, size.byteCount > 0 { transfer.maximumBodyByteCount = size.byteCount }
        transfer.redirects.follows = options.location || options.locationTrusted
        transfer.redirects.trustsEveryHost = options.locationTrusted
        if let count = options.maxRedirects {
            guard count >= -1 else { throw Self.usage("option --max-redirs: expected a proper numerical parameter") }
            transfer.redirects.maximumCount = count
        }
        if let count = options.retry, count < 0 { throw Self.usage("option --retry: expected a positive numerical parameter") }
        transfer.redirects.keepsPost301 = options.post301
        transfer.redirects.keepsPost302 = options.post302
        transfer.redirects.keepsPost303 = options.post303

        var request = RequestOptions()
        request.userAgent = [UInt8]((options.userAgent ?? "swurl/\(SwurlTool.version)").utf8)
        if options.version == .http1_0 { request.version = .http1_0 }
        request.acceptsCompression = options.compressed
        if let method = options.request { request.customMethod = [UInt8](method.utf8) }
        if let target = options.requestTarget { request.target = [UInt8](target.utf8) }
        if let timeout = options.expectTimeout { request.expectTimeout = Swift.max(timeout.nanoseconds, 1) }
        if let referer = options.referer {
            var bytes = [UInt8](referer.utf8)
            if referer.hasSuffix(";auto") {
                request.refersAutomatically = true
                bytes.removeLast(5)
            }
            request.referer = bytes
        }
        for line in options.headers { try addHeader([UInt8](line.utf8), to: &request) }
        try prepareCookies(&request)
        // A token comes before a name and password.
        if let bearer = options.bearer {
            request.authorization = [UInt8]("Bearer \(bearer)".utf8)
        } else if let user = options.user, user != ":" {
            let (name, password) = try credentials(user, whose: "host")
            request.authorization = basicAuthorization(user: name, password: password)
        }
        if let range = options.range {
            // A start alone is to the end (curl warns, and does as it's meant).
            request.range = [UInt8](range.utf8)
            if !range.utf8.contains(UInt8(ascii: "-")) {
                messages.warning("A specified range MUST include at least one dash (-). Appending one for you")
                request.range.append(UInt8(ascii: "-"))
            }
        }
        for value in options.urlQuery {
            var data = QueryData()
            do { try data.append([UInt8](value.utf8)) } catch { throw unreadable("--url-query", error.path) }
            append(data.bytes ?? [], toQuery: &query)
        }
        try prepareBody(&request)
        transfer.request = request
    }

    private func append(_ part: [UInt8], toQuery query: inout [UInt8]) {
        if !query.isEmpty, !part.isEmpty { query.append(UInt8(ascii: "&")) }
        query.append(contentsOf: part)
    }

    /// A file an option names that can't be read, told as curl does: what, then where, then the way to the help.
    private func unreadable(_ option: String, _ path: String) -> TransferError {
        messages.error("Failed to open \(path)")
        messages.error("option \(option): error encountered when reading a file\nswurl: try 'swurl --help' for more information")
        return TransferError(.readError, "")
    }

    private func addHeader(_ line: [UInt8], to request: inout RequestOptions) throws(TransferError) {
        guard line.first == UInt8(ascii: "@") else {
            if let header = CustomHeader(line) { request.headers.append(header) }
            return
        }
        guard let text = contents(of: Array(line.dropFirst())) else {
            throw unreadable("-H", String(decoding: line.dropFirst(), as: UTF8.self))
        }
        for var line in text.split(separator: 0x0A) {
            if line.last == 0x0D { line.removeLast() }
            // Comments, as in curl's files.
            guard line.first != UInt8(ascii: "#"), let header = CustomHeader(Array(line)) else { continue }
            request.headers.append(header)
        }
    }

    private func prepareCookies(_ request: inout RequestOptions) throws(TransferError) {
        for value in options.cookies {
            // Without a `=` it names a file of cookies.
            guard value.utf8.contains(UInt8(ascii: "=")) else {
                if client.jar == nil { client.jar = CookieJar(dropsSessionCookies: options.junkSessionCookies) }
                if client.jar!.load(path: [UInt8](value.utf8), now: Int(Timestamp.now.seconds)) != .loaded, options.verbose {
                    messages.print("* WARNING: failed to open cookie file \"\(value)\"\n")
                }
                continue
            }
            if !request.cookies.isEmpty { request.cookies.append(contentsOf: "; ".utf8) }
            request.cookies.append(contentsOf: value.utf8)
        }
        if options.cookieJar != nil, client.jar == nil { client.jar = CookieJar(dropsSessionCookies: options.junkSessionCookies) }
    }

    /// `user:password`, the password asked for when it isn't there.
    private func credentials(_ text: String, whose: String) throws(TransferError) -> (user: [UInt8], password: [UInt8]) {
        let bytes = [UInt8](text.utf8)
        if let colon = bytes.firstIndex(of: UInt8(ascii: ":")) { return (Array(bytes[..<colon]), Array(bytes[(colon + 1)...])) }
        var buffer = [CChar](repeating: 0, count: 1024)
        // Unsafe: `readpassphrase` fills the buffer with a C string. Safe: it's given the buffer's size.
        let read = buffer.withUnsafeMutableBufferPointer { buffer in
            unsafe readpassphrase("Enter \(whose) password for user '\(text)':", buffer.baseAddress!, buffer.count, RPP_ECHO_OFF) != nil
        }
        guard read else { throw Self.usage("Failed to read the password") }
        return (bytes, buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)))
    }

    private func prepareBody(_ request: inout RequestOptions) throws(TransferError) {
        // Each kind of data is collected apart; they're one body, in the order given.
        var parts: [(option: DataOption, value: Ordered)] = []
        parts += options.data.map { (.data, $0) }
        parts += options.dataRaw.map { (.raw, $0) }
        parts += options.dataBinary.map { (.binary, $0) }
        parts += options.dataURLEncode.map { (.urlEncode, $0) }
        parts += options.json.map { (.json, $0) }
        parts.sort { $0.value.order < $1.value.order }
        if options.head { request.kind = .head }
        if !options.forms.isEmpty || !options.formStrings.isEmpty {
            guard parts.isEmpty else { throw conflict("multipart formpost (-F, --form)", "POST (-d, --data)") }
            guard !options.head else { throw conflict("multipart formpost (-F, --form)", "HEAD (-I, --head)") }
            guard options.uploads.isEmpty else { throw conflict("multipart formpost (-F, --form)", "PUT (-T, --upload-file)") }
            return try prepareForm(&request)
        }
        guard !parts.isEmpty else {
            if options.head, !options.uploads.isEmpty { throw conflict("PUT (-T, --upload-file)", "HEAD (-I, --head)") }
            return
        }
        if !options.get {
            guard !options.head else { throw conflict("POST (-d, --data)", "HEAD (-I, --head)") }
            guard options.uploads.isEmpty else { throw conflict("POST (-d, --data)", "PUT (-T, --upload-file)") }
            request.kind = .post
            // One file, taken as it is: sent from where it lies.
            if parts.count == 1, parts[0].option == .binary || parts[0].option == .json, parts[0].value.value.first == UInt8(ascii: "@"),
               let body = Self.regularFile(Array(parts[0].value.value.dropFirst())) {
                request.body = body
                if parts[0].option == .json { useJSON(&request) }
                return
            }
        }
        var data = PostData()
        for part in parts {
            do { try data.append(part.option, part.value.value) } catch { throw unreadable(part.option.name, error.path) }
        }
        if data.isJSON { useJSON(&request) }
        if options.get { append(data.bytes, toQuery: &query) } else { request.body = .bytes(data.bytes) }
    }

    private func prepareForm(_ request: inout RequestOptions) throws(TransferError) {
        var form = MultipartForm()
        form.escapesWithBackslash = options.formEscape
        let fields = (options.forms.map { ($0, false) } + options.formStrings.map { ($0, true) }).sorted { $0.0.order < $1.0.order }
        for (field, isLiteral) in fields { try form.add(field.value, isLiteral: isLiteral) }
        for warning in form.warnings { messages.warning(String(decoding: warning, as: UTF8.self)) }
        request.kind = .post
        request.body = try .multipart(form.body(contentType: request.value(ofHeader: "content-type")))
    }

    private func useJSON(_ request: inout RequestOptions) {
        request.contentType = ""
        for line in ["Content-Type: application/json", "Accept: application/json"] {
            let header = CustomHeader([UInt8](line.utf8))!
            guard !request.hasHeader(named: line.hasPrefix("A") ? "accept" : "content-type") else { continue }
            request.headers.append(header)
        }
    }

    /// A file large enough to be worth sending from the disk; `nil` for anything else, which is read.
    private static func regularFile(_ path: [UInt8]) -> RequestBody? {
        guard path != [UInt8(ascii: "-")] else { return nil }
        let descriptor = openFile(path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        var information = stat()
        // Unsafe: `fstat` fills the structure. Safe: it's one of its own.
        guard unsafe fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG, information.st_size > 64 << 10 else {
            close(descriptor)
            return nil
        }
        return .file(descriptor: descriptor, offset: 0, count: Int(information.st_size))
    }

    private func conflict(_ first: String, _ second: String) -> TransferError {
        messages.warning("You can only select one HTTP request method! You asked for both \(first) and \(second).")
        return TransferError(.failedInitialization, "")
    }

    private func prepareConnection() throws(TransferError) {
        var connection = ConnectionOptions()
        connection.family = options.ipv4 ? .v4 : options.ipv6 ? .v6 : .any
        connection.connectTimeout = options.connectTimeout?.nanoseconds ?? 0
        connection.transferTimeout = options.maxTime?.nanoseconds ?? 0
        if let delay = options.happyEyeballs { connection.happyEyeballsDelay = UInt64(clamping: delay) &* 1_000_000 }
        connection.keepaliveSeconds = options.noKeepalive ? 0 : Int32(clamping: options.keepaliveTime ?? 60)
        if let path = options.unixSocket { connection.unixSocketPath = [UInt8](path.utf8) }
        for text in options.resolve {
            // host:port:address[,address]…, a leading + meaning what's true here anyway: that the entry isn't kept for ever.
            var bytes = [UInt8](text.utf8)
            if bytes.first == UInt8(ascii: "+") { bytes.removeFirst() }
            // `-host:port` forgets an entry: there are none to forget.
            if bytes.first == UInt8(ascii: "-") { continue }
            let fields = bytes.split(separator: UInt8(ascii: ":"), maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, let port = UInt16(String(decoding: fields[1], as: UTF8.self)) else {
                throw TransferError(.optionSyntax, "Could not parse CURLOPT_RESOLVE entry '\(text)'")
            }
            let addresses = fields[2].split(separator: UInt8(ascii: ",")).map(Self.withoutBrackets)
            connection.overrides.append(.init(host: Array(fields[0]), port: port, addresses: addresses))
        }
        for text in options.connectTo {
            guard let route = Self.route([UInt8](text.utf8)) else { throw Self.usage("Couldn't parse --connect-to '\(text)'") }
            connection.routes.append(route)
        }
        transfer.connection = connection
        transfer.tls.verifies = !options.insecure
        transfer.tls.offersProtocols = !options.noALPN
        if options.tls1_3 { transfer.tls.minimumVersion = .tls1_3 }
        switch options.newestTLS {
        case nil, "default", "1.3": break
        case "1.2": transfer.tls.maximumVersion = .tls1_2
        case "1.1": transfer.tls.maximumVersion = .tls1_1
        case "1.0": transfer.tls.maximumVersion = .tls1_0
        default: throw Self.usage("option --tls-max: is badly used here")
        }
        // (curl names whichever came last.)
        guard transfer.tls.maximumVersion >= (options.oldestTLS == .tls1_3 ? .tls1_3 : options.oldestTLS == .tls1_2 ? .tls1_2 : .tls1_0) else {
            throw Self.usage("--tls-max set lower than minimum accepted version\nswurl: option --tls-max: is badly used here")
        }
        transfer.tls.offersHTTP2 = options.version != .http1_0 && options.version != .http1_1
        transfer.http3 = options.version == .http3 ? .preferred : options.version == .http3Only ? .only : .never
        transfer.assumesHTTP2 = options.version == .priorKnowledge
        if let path = options.caCertificates.map({ [UInt8]($0.utf8) }) ?? Self.environment("CURL_CA_BUNDLE") ?? Self.environment("SSL_CERT_FILE") {
            transfer.tls.rootFiles = [path]
        }
        var proxies = ProxySettings()
        if let text = options.proxy {
            // For every URL; an empty one is for none, whatever the environment says.
            if !text.isEmpty { proxies.plain = try Self.proxy([UInt8](text.utf8), user: options.proxyUser) }
            proxies.secure = proxies.plain
        } else {
            // (HTTP_PROXY isn't read, as curl doesn't: a CGI program gets it from its caller.)
            let every = Self.environment("all_proxy") ?? Self.environment("ALL_PROXY")
            if let text = Self.environment("http_proxy") ?? every { proxies.plain = try Self.proxy(text, user: options.proxyUser) }
            let secure = Self.environment("https_proxy") ?? Self.environment("HTTPS_PROXY") ?? every
            if let text = secure { proxies.secure = try Self.proxy(text, user: options.proxyUser) }
        }
        guard proxies.plain != nil || proxies.secure != nil else { return }
        proxies.bypassed = options.noProxy.map { [UInt8]($0.utf8) } ?? Self.environment("no_proxy") ?? Self.environment("NO_PROXY") ?? []
        transfer.proxies = proxies
    }

    private static func withoutBrackets(_ text: ArraySlice<UInt8>) -> [UInt8] {
        text.first == UInt8(ascii: "[") && text.last == UInt8(ascii: "]") ? Array(text.dropFirst().dropLast()) : Array(text)
    }

    /// `host:port:other:port`, any of them empty, an IPv6 address in brackets.
    private static func route(_ text: [UInt8]) -> ConnectionOptions.Route? {
        var fields: [ArraySlice<UInt8>] = [], start = 0, inBrackets = false
        for (index, byte) in text.enumerated() {
            if byte == UInt8(ascii: "[") { inBrackets = true } else if byte == UInt8(ascii: "]") { inBrackets = false }
            if byte == UInt8(ascii: ":"), !inBrackets {
                fields.append(text[start..<index])
                start = index + 1
            }
        }
        fields.append(text[start...])
        guard fields.count == 4 else { return nil }
        func port(_ text: ArraySlice<UInt8>) -> UInt16? { text.isEmpty ? 0 : UInt16(String(decoding: text, as: UTF8.self)) }
        guard let port1 = port(fields[1]), let port2 = port(fields[3]) else { return nil }
        return .init(host: withoutBrackets(fields[0]), port: port1, targetHost: withoutBrackets(fields[2]), targetPort: port2)
    }

    private static func environment(_ name: String) -> [UInt8]? {
        // Unsafe: C's string for the variable. Safe: copied at once, and nothing here changes the environment.
        guard let value = unsafe getenv(name) else { return nil }
        let text = unsafe String(cString: value)
        return text.isEmpty ? nil : [UInt8](text.utf8)
    }

    private static func proxy(_ text: [UInt8], user: String?) throws(TransferError) -> ProxyOptions {
        let url: HTTPURL
        do {
            // Without a port, curl's proxies are on 1080.
            url = try HTTPURL(parsing: text.span.bytes)
            guard url.scheme == .http else { throw HTTPURLError.unsupportedScheme }
        } catch {
            throw TransferError(.couldNotConnect, "Unsupported proxy scheme for '\(String(decoding: text, as: UTF8.self))'")
        }
        var withPort = url
        if !url.hasExplicitPort {
            var bytes = text
            while bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
            bytes.append(contentsOf: ":1080".utf8)
            if let better = try? HTTPURL(parsing: bytes.span.bytes) { withPort = better }
        }
        var authorization: [UInt8] = []
        if let user {
            let bytes = [UInt8](user.utf8)
            let colon = bytes.firstIndex(of: UInt8(ascii: ":")) ?? bytes.count
            authorization = basicAuthorization(user: Array(bytes[..<colon]), password: Array(bytes.dropFirst(colon + 1)))
        } else if let own = withPort.basicAuthorization {
            authorization = own
        }
        return ProxyOptions(url: withPort, authorization: authorization)
    }

    // MARK: The URLs

    /// Requests every URL.
    ///
    /// - Returns: The exit code: the last transfer's, as curl's.
    func run() -> Int32 {
        let urls = options.allURLs
        guard !urls.isEmpty else {
            messages.error(2, "no URL specified\nswurl: try 'swurl --help' for more information")
            return 2
        }
        let outputs = outputList()
        if outputs.count > urls.count { messages.warning("Got more output options than URLs") }
        var code: Int32 = 0, number = 0
        for (index, text) in urls.enumerated() {
            let output = index < outputs.count ? outputs[index] : options.remoteNameAll ? .remote : .standard
            let upload = index < options.uploads.count ? [UInt8](options.uploads[index].utf8) : nil
            do {
                var uploads: URLGlob? = nil
                if let upload, !options.globOff { uploads = try URLGlob(upload) }
                var nextUpload = uploads?.next() ?? upload
                repeat {
                    var glob: URLGlob?
                    if !options.globOff { glob = try URLGlob([UInt8](text.utf8)) }
                    var next = glob == nil ? [UInt8](text.utf8) : glob?.next()
                    while let url = next {
                        code = transferOne(url, output, upload: nextUpload, glob: glob, number: number)
                        number += 1
                        if code != 0, options.failEarly { return code }
                        next = glob?.next()
                    }
                    nextUpload = uploads?.next()
                } while nextUpload != nil
            } catch {
                messages.error(error.code.rawValue, error.message)
                return error.code.rawValue
            }
        }
        return code
    }

    /// Where a URL's body goes, by the command line.
    private enum OutputOption { case standard, remote, named([UInt8]) }

    /// `-o` and `-O`, which are used up in the order given, one for each URL.
    private func outputList() -> [OutputOption] {
        options.outputs.map { $0.value == [UInt8](Arguments.remoteName.utf8) ? .remote : .named($0.value) }
    }

    // MARK: One URL

    private func transferOne(_ text: [UInt8], _ output: OutputOption, upload: [UInt8]?, glob: URLGlob?, number: Int) -> Int32 {
        var info = TransferInfo()
        var fileName: [UInt8]?
        do throws(TransferError) {
            try transferOne(text, output, upload: upload, glob: glob, &info, &fileName)
            finish(text, number, info, nil, fileName)
            return 0
        } catch {
            // `--fail-with-body` has its message, everything else is said here.
            messages.show(error)
            finish(text, number, info, error, fileName)
            return error.code.rawValue
        }
    }

    /// `-w`.
    private func finish(_ url: [UInt8], _ number: Int, _ info: TransferInfo, _ error: TransferError?, _ fileName: [UInt8]?) {
        if let path = options.cookieJar { try? client.jar?.save(path: [UInt8](path.utf8), now: Int(Timestamp.now.seconds)) }
        guard let format else { return }
        var info = info
        if info.ended == 0 { info.ended = now() }
        var context = WriteOutContext(info: info, exitCode: error?.code.rawValue ?? 0, errorMessage: [UInt8]((error?.message ?? "").utf8),
                                      url: url, urlNumber: number, fileName: fileName)
        context.referer = transfer.request.referer
        for segment in WriteOut.expand(format, context) {
            switch segment.destination {
            case .standardOutput: writeAll(STDOUT_FILENO, segment.bytes)
            case .standardError: writeAll(messages.descriptor, segment.bytes)
            case let .file(name, appends):
                let descriptor = openFile(name, O_WRONLY | O_CREAT | (appends ? O_APPEND : O_TRUNC))
                if descriptor >= 0 {
                    writeAll(descriptor, segment.bytes)
                    close(descriptor)
                } else {
                    writeAll(STDOUT_FILENO, segment.bytes)
                }
            }
        }
    }

    private func transferOne(
        _ text: [UInt8], _ output: OutputOption, upload: [UInt8]?, glob: URLGlob?, _ info: inout TransferInfo, _ fileName: inout [UInt8]?
    ) throws(TransferError) {
        var url = try parse(text)
        var transfer = transfer
        if let upload { try prepareUpload(upload, &url, &transfer.request) }
        defer { if case let .file(descriptor, _, _) = transfer.request.body, upload != nil { close(descriptor) } }
        if !query.isEmpty { url = try adding(query, to: url) }

        var settings = Output.Settings()
        settings.directory = options.outputDirectory.map { [UInt8]($0.utf8) + [UInt8(ascii: "/")] } ?? []
        let destination = try destination(output, url, glob, settings.directory)
        if case let .file(path) = destination {
            fileName = path
            if options.skipExisting, SystemFile.exists(path) {
                messages.note("skips transfer, \"\(String(decoding: path, as: UTF8.self))\" exists locally")
                return
            }
        }
        settings.showsHeaders = options.showHeaders || options.head
        settings.isVerbose = options.verbose
        settings.failsOnError = options.fail && !options.failWithBody
        settings.headerDescriptor = headerDescriptor
        settings.createsDirectories = options.createDirectories
        settings.clobbers = options.clobber ? true : options.noClobber ? false : nil
        settings.keepsLastModified = options.remoteTime
        settings.decodes = options.compressed
        settings.limitsSize = options.maxFileSize != nil
        if case .remote = output { settings.takesServerName = options.remoteHeaderName }
        settings.resumeOffset = try resumeOffset(destination)
        if settings.resumeOffset > 0, transfer.request.kind == .post || transfer.request.kind == .put {
            throw TransferError(.badArgument, "HTTP upload cannot be resumed")
        }
        transfer.request.resumeOffset = settings.resumeOffset

        // The terminal: no binary, no progress over the body.
        let isStandard = if case .standardOutput = destination { true } else { false }
        let wantsMeter = !options.silent && !options.noProgressMeter && !options.verbose || options.progressBar && !options.silent
        if isStandard, wantsMeter || !options.silent || settings.showsHeaders { settings.guardsTerminal = isTerminal() }
        settings.stylesHeaders = settings.guardsTerminal && !options.noStyledOutput && settings.showsHeaders
        let asksForTerminal = if case .named([UInt8(ascii: "-")]) = output { true } else { false }
        if !options.noProgressMeter || options.progressBar, !options.silent, !settings.guardsTerminal {
            if options.progressBar { settings.showsBar = true } else { settings.showsMeter = true }
        }
        if asksForTerminal { settings.guardsTerminal = false }
        transfer.reportsProgress = settings.showsBar || settings.showsMeter
        transfer.wantsAddresses = options.verbose || format != nil
        transfer.wantsDetails = format != nil

        var target = Output(destination, settings, messages)
        try perform(url, transfer, &target, &info)
        fileName = target.fileName
    }

    private func parse(_ text: [UInt8]) throws(TransferError) -> HTTPURL {
        do {
            return try HTTPURL(parsing: text.span.bytes, options: options.pathAsIs ? .pathAsIs : [])
        } catch {
            if error == .unsupportedScheme, let scheme = HTTPURL.scheme(of: text.span.bytes) {
                throw TransferError(.unsupportedProtocol, "Protocol \"\(String(decoding: [UInt8](copying: scheme), as: UTF8.self))\" not supported")
            }
            throw TransferError(.malformedURL, "URL rejected: \(error.curlDescription)")
        }
    }

    private func adding(_ query: [UInt8], to url: HTTPURL) throws(TransferError) -> HTTPURL {
        // Read again whole: what's added is judged as part of a URL (a space is refused, a `#` ends it), as curl does.
        var text = [UInt8](copying: url.bytes)
        if let fragment = url.fragment { text.removeLast(fragment.byteCount + 1) }
        if let existing = url.query { if existing.byteCount > 0 { text.append(UInt8(ascii: "&")) } } else { text.append(UInt8(ascii: "?")) }
        text.append(contentsOf: query)
        do { return try HTTPURL(parsing: text.span.bytes, options: options.pathAsIs ? .pathAsIs : []) } catch { throw TransferError(.malformedURL, "URL rejected: \(error.curlDescription)") }
    }

    /// `-T`: the body, and the file's name at the end of a URL that names a folder.
    private func prepareUpload(_ path: [UInt8], _ url: inout HTTPURL, _ request: inout RequestOptions) throws(TransferError) {
        request.kind = .put
        if path == [UInt8(ascii: "-")] || path == [UInt8(ascii: ".")] {
            request.body = .stream(descriptor: STDIN_FILENO)
            return
        }
        if url.path.byte(at: url.path.byteCount - 1) == UInt8(ascii: "/"), url.query == nil {
            let name = path.lastIndex(of: UInt8(ascii: "/")).map { Array(path[($0 + 1)...]) } ?? path
            var encoded: [UInt8] = []
            PercentEncoding.append(name, to: &encoded)
            do { url = try url.resolving(encoded.span.bytes) } catch { throw TransferError(.malformedURL, "URL rejected: \(error.curlDescription)") }
        }
        let descriptor = openFile(path, O_RDONLY)
        var information = stat()
        // Unsafe: `fstat` fills the structure. Safe: it's one of its own.
        guard descriptor >= 0, unsafe fstat(descriptor, &information) == 0 else {
            messages.error("cannot open '\(String(decoding: path, as: UTF8.self))'\nswurl: try 'swurl --help' for more information")
            throw TransferError(.readError, "Failed to open/read local data from file/application")
        }
        guard information.st_mode & S_IFMT == S_IFREG else {
            request.body = .stream(descriptor: descriptor)
            return
        }
        request.body = .file(descriptor: descriptor, offset: 0, count: Int(information.st_size))
    }

    private func destination(_ output: OutputOption, _ url: HTTPURL, _ glob: URLGlob?, _ directory: [UInt8]) throws(TransferError) -> Output.Destination {
        switch output {
        case .standard: return .standardOutput
        case .remote:
            // The URL's last part (`/a/b/` names `b`), or curl's word for none.
            var path = [UInt8](copying: url.path)
            while path.last == UInt8(ascii: "/") { path.removeLast() }
            // After a backslash too, as curl: some systems' separator.
            var name = path.lastIndex { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") }.map { Array(path[($0 + 1)...]) } ?? path
            if name.isEmpty || name == [0x2E] || name == [0x2E, 0x2E] {
                name = [UInt8]("curl_response".utf8)
                messages.warning("No remote filename, uses \"curl_response\"")
            }
            return .file(directory + name)
        case let .named(name):
            if name == [UInt8(ascii: "-")] { return .standardOutput }
            var path = name
            if let glob {
                do { path = try glob.substituting(into: name) } catch { throw TransferError(.failedInitialization, error.message) }
            }
            if path == [UInt8]("/dev/null".utf8) { return .nothing }
            return .file(path.first == UInt8(ascii: "/") && directory.isEmpty ? path : directory + path)
        }
    }

    /// `-C`: the offset given, or the file's size.
    private func resumeOffset(_ destination: Output.Destination) throws(TransferError) -> Int {
        guard let text = options.continueAt else { return 0 }
        if text == "-" {
            guard case let .file(path) = destination else { return 0 }
            var information = stat()
            // Unsafe: `stat` fills the structure. Safe: it's one of its own.
            return unsafe withPath(path) { unsafe stat($0, &information) } == 0 ? Int(information.st_size) : 0
        }
        guard let offset = Int(text), offset >= 0 else { throw Self.usage("option -C: expected a proper numerical parameter") }
        return offset
    }

    private func isTerminal() -> Bool {
        if let standardOutputIsTerminal { return standardOutputIsTerminal }
        let answer = isatty(STDOUT_FILENO) == 1
        standardOutputIsTerminal = answer
        return answer
    }

    // MARK: Tries

    private func perform(_ url: HTTPURL, _ transfer: TransferOptions, _ output: inout Output, _ info: inout TransferInfo) throws(TransferError) {
        let start = now()
        var remaining = options.retry ?? 0
        var delay = options.retryDelay?.nanoseconds ?? 0
        let growsDelay = delay == 0
        if growsDelay { delay = 1_000_000_000 }
        while true {
            var failure: TransferError?
            let retries = info.retryCount
            info = TransferInfo()
            info.retryCount = retries
            do throws(TransferError) { try client.perform(url, transfer, handler: &output, info: &info) } catch { failure = error }
            if info.ended == 0 || failure != nil { info.ended = now() }
            output.endProgress(info)
            let code = failure?.code ?? (options.failWithBody && info.status >= 400 ? .httpError : nil)
            if remaining > 0, let reason = passingProblem(failure, info.status) {
                var wait = delay
                let asked = output.retryDelay(unixTime: Int(Timestamp.now.seconds))
                // At most what curl waits, 49 days: a server's number can be any.
                if asked > 0 { wait = UInt64(Swift.min(asked, Int(UInt32.max) / 1000)) * 1_000_000_000 }
                let elapsed = now() - start
                let limit = options.retryMaxTime?.nanoseconds ?? 0
                if limit > 0, elapsed < limit, asked > 0, wait > limit - elapsed {
                    messages.warning("The Retry-After: time would make this command line exceed the maximum allowed time for retries.")
                } else if limit == 0 || elapsed < limit {
                    if let code { messages.error(code.rawValue, failure?.message ?? "The requested URL returned error: \(info.status)") }
                    let seconds = wait / 1_000_000_000, milliseconds = wait / 1_000_000 % 1000
                    let fraction = milliseconds == 0 ? "" : "." + String(1000 + milliseconds).dropFirst()
                    messages.warning("Problem \(reason). Retrying in \(seconds)\(fraction) second\(wait == 1_000_000_000 ? "" : "s"). \(remaining) retr\(remaining > 1 ? "ies" : "y") left.")
                    sleep(nanoseconds: wait)
                    remaining -= 1
                    info.retryCount += 1
                    output.startOver()
                    if growsDelay { delay = Swift.min(delay * 2, 600_000_000_000) }
                    continue
                }
            }
            if let failure {
                if options.removeOnError { output.removeFile() }
                throw failure
            }
            try output.succeed()
            if options.failWithBody, info.status >= 400 { throw TransferError(.httpError, "The requested URL returned error: \(info.status)") }
            return
        }
    }

    /// Why a try may be worth repeating, in curl's words; `nil` if it isn't.
    private func passingProblem(_ failure: TransferError?, _ status: Int) -> String? {
        if let failure {
            switch failure.code {
            case .timedOut, .couldNotResolveHost, .couldNotResolveProxy: return ": timeout"
            case .couldNotConnect where options.retryRefused && failure.systemError == ECONNREFUSED: return ": connection refused"
            case .httpError: break
            default: return options.retryAllErrors ? "(retrying all errors)" : nil
            }
        }
        switch status {
        case 408, 429, 500, 502, 503, 504, 522, 524: return ": HTTP error"
        default: return failure != nil && options.retryAllErrors ? "(retrying all errors)" : nil
        }
    }

    private func sleep(nanoseconds: UInt64) {
        let deadline = Deadline(after: nanoseconds, from: now())
        // (Without descriptors it only waits; a signal ends the wait early.)
        while deadline.pollTimeout > 0 { poll(nil, 0, deadline.pollTimeout) }
    }
}
