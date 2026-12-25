import Bytes
import BytesCrypto
internal import BytesSockets
import Darwin
import FileBytes
import HTTPBytes
import SwurlCore

/// One run of the command: its URLs, one after the other, over the connections they share.
///
/// A class, for the compiler: as a `~Copyable` structure, its options (85 properties, each a wrapper) kept the move checker busy for
/// minutes (Swift 6.4.4).
final class Session {
    let options: Swurl
    let messages: Messages
    let client: Client
    private var transfer = TransferOptions()
    private(set) var format: [UInt8]?
    private var headerDescriptor: Int32 = -1
    /// What `-G` and `--url-query` add to every URL.
    private var query: [UInt8] = []
    private var timeCondition: TimeCondition?
    /// When the last transfer started (`--rate`), or 0.
    private var lastStart: UInt64 = 0
    /// How many URLs there were, in the commands before this one too.
    private var number = 0
    private var manners = Manners()
    /// (Read from the options once, as ``Manners`` are.)
    private var keptFiles: (hosts: KeptFile?, alternatives: KeptFile?, jar: KeptFile?)
    /// A terminal takes the body when there's no `-o`; `nil` until asked.
    private var standardOutputIsTerminal: Bool?

    /// - Parameter previous: The one before `--next`: its connections and cookies are used on.
    init(_ options: Swurl, _ messages: Messages, after previous: Session?) throws(TransferError) {
        self.options = options
        self.messages = messages
        client = previous?.client ?? Client()
        lastStart = previous?.lastStart ?? 0
        number = previous?.number ?? 0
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
                headerDescriptor = FileIO.open(bytes, O_WRONLY | O_CREAT | O_TRUNC)
                guard headerDescriptor >= 0 else {
                    messages.error("Failed to open \(path)")
                    throw TransferError(.writeError, "Failed writing received data to disk/application")
                }
            }
        }
        manners = Manners(options)
        manners.settings.timeCondition = timeCondition
        manners.settings.headerDescriptor = headerDescriptor
        keptFiles.hosts = options.hsts.map { KeptFile(path: [UInt8]($0.utf8)) }
        keptFiles.alternatives = options.alternativeServices.last.map { KeptFile(path: [UInt8]($0.utf8)) }
        keptFiles.jar = options.cookieJar.map { KeptFile(path: [UInt8]($0.utf8), writesDash: true) }
        transfer.wantsHeadText = manners.settings.showsHeaders || headerDescriptor >= 0 || messages.trace != nil
        transfer.wantsAddresses = messages.isVerbose || format != nil
        transfer.wantsDetails = format != nil || manners.setsAttributes
    }

    /// What the options say of each transfer, read once. (There are 3.5 KB of them, with a hundred references and each in a wrapper of the parser's: a
    /// property costs a call through its generic code, and some reads a copy of them all.)
    private struct Manners {
        /// What's the same for every output.
        var settings = Output.Settings()
        var takesServerName = false, failsWithBody = false, removesOnError = false, skipsExisting = false, setsAttributes = false, createsDirectories = false
        var isSilent = false, showsBar = false, hidesMeter = false, hidesStyles = false
        var retriesRefused = false, retriesAll = false, retryCount = 0, retryDelay: UInt64 = 0, retryTime: UInt64 = 0
        var continueAt: String?, etagSave: [UInt8]?
        /// With the `://` after it.
        var defaultScheme: [UInt8]?
        var parsing: HTTPURL.Options = []

        init() {}

        init(_ options: borrowing Swurl) {
            settings.directory = options.outputDirectory.map { [UInt8]($0.utf8) + [UInt8(ascii: "/")] } ?? []
            settings.showsHeaders = options.showHeaders || options.head
            settings.hidesConnectHeaders = options.suppressConnectHeaders
            settings.asksForRange = options.range != nil
            settings.savesETag = options.etagSave != nil
            settings.failsOnError = options.fail && !options.failWithBody
            settings.createsDirectories = options.createDirectories
            settings.clobbers = options.clobber ? true : options.noClobber ? false : nil
            settings.keepsLastModified = options.remoteTime
            settings.decodes = options.compressed || options.transferCompressed
            settings.limitsSize = options.maxFileSize != nil
            takesServerName = options.remoteHeaderName
            failsWithBody = options.failWithBody
            removesOnError = options.removeOnError
            skipsExisting = options.skipExisting
            setsAttributes = options.setsAttributes
            createsDirectories = options.createDirectories
            isSilent = options.silent
            showsBar = options.progressBar
            hidesMeter = options.noProgressMeter
            hidesStyles = options.noStyledOutput
            retriesRefused = options.retryRefused
            retriesAll = options.retryAllErrors
            retryCount = options.retry ?? 0
            retryDelay = options.retryDelay?.nanoseconds ?? 0
            retryTime = options.retryMaxTime?.nanoseconds ?? 0
            continueAt = options.continueAt
            etagSave = options.etagSave.map { [UInt8]($0.utf8) }
            defaultScheme = options.defaultScheme.map { [UInt8]("\($0)://".utf8) }
            if options.pathAsIs { parsing = .pathAsIs }
        }
    }

    /// A command line that can't be: exit code 2.
    static func usage(_ message: String) -> TransferError { TransferError(.failedInitialization, message) }

    /// `-E`'s value: a file, and after a colon that no backslash escapes, a password.
    static func certificateFile(_ text: [UInt8]) -> (file: [UInt8], password: SecretBytes?) {
        var file: [UInt8] = [], index = 0
        while index < text.count {
            let byte = text[index]
            index += 1
            if byte == UInt8(ascii: ":") { return (file, index < text.count ? SecretBytes(copying: text.span.bytes.extracting(droppingFirst: index)) : nil) }
            if byte == UInt8(ascii: "\\"), index < text.count {
                // (Before any other character it's itself.)
                if text[index] != byte, text[index] != UInt8(ascii: ":") { file.append(byte) }
                file.append(text[index])
                index += 1
            } else {
                file.append(byte)
            }
        }
        return (file, nil)
    }

    /// What can't go together, and files that must be there, in curl's words: looked at before the first of several commands runs.
    static func check(_ options: Swurl, _ messages: Messages) throws(TransferError) {
        for (path, option) in [
            (options.netrcFile, "--netrc-file"), (options.caCertificates, "--cacert"), (options.proxyCACertificates, "--proxy-cacert"),
            (options.revocationLists, "--crlfile"), (options.proxyRevocationLists, "--proxy-crlfile"),
        ] {
            guard let path, !FileIO.exists([UInt8](path.utf8)) else { continue }
            messages.problem("The file '\(path)' provided to \(option) does not exist")
            throw usage("option \(option): is badly used here")
        }
        if let name = options.defaultScheme, !URLSchemes.isKnown(name) { throw TransferError(.unsupportedProtocol, "option --proto-default: a specified protocol is unsupported by libcurl") }
        if let mode = options.createFileMode {
            guard let mode = Int(mode, radix: 8), mode >= 0 else { throw usage("option --create-file-mode: expected a proper numerical parameter") }
            guard mode <= 0o777 else { throw usage("option --create-file-mode: too large number") }
        }
        _ = try schemes(options.schemes, "--proto", messages)
        _ = try schemes(options.redirectSchemes, "--proto-redir", messages)
        guard options.continueAt != nil else { return }
        if options.range != nil { throw Self.usage("--continue-at is mutually exclusive with --range") }
        if options.removeOnError { throw Self.usage("--continue-at is mutually exclusive with --remove-on-error") }
        if options.noClobber { throw Self.usage("--continue-at is mutually exclusive with --no-clobber") }
        if options.remoteHeaderName { throw Self.usage("--continue-at and --remote-header-name cannot be combined") }
    }

    private static func schemes(_ text: String?, _ option: String, _ messages: Messages) throws(TransferError) -> URLSchemes {
        guard let text else { return URLSchemes() }
        do { return try URLSchemes(text, isForRedirects: option == "--proto-redir") } catch {
            if case let .unknown(name) = error { messages.problem("unrecognized protocol '\(name)'") }
            throw usage("option \(option): is badly used here")
        }
    }

    // MARK: What stays the same for every URL

    private func prepareRequest() throws(TransferError) {
        transfer.keepsPath = options.pathAsIs
        transfer.keepsFraming = options.raw
        transfer.ignoresLength = options.ignoreContentLength
        transfer.acceptsHeadless = options.http09
        if let path = options.hsts {
            // One list for a command, whose files all add to it.
            if client.strictHosts == nil { client.strictHosts = StrictHosts() }
            client.strictHosts!.load(path: [UInt8](path.utf8))
        }
        transfer.strictHosts = client.strictHosts
        // (Of several files the last alone, as curl does whatever its manual says.)
        if let path = options.alternativeServices.last {
            if client.alternatives == nil { client.alternatives = AlternativeServices() }
            client.alternatives!.load(path: [UInt8](path.utf8))
        }
        // (Unlike --hsts's list, not for the commands after --next that don't say so.)
        transfer.alternatives = options.alternativeServices.isEmpty ? nil : client.alternatives
        transfer.acceptsAlternativeHTTP3 = options.version == .http2 && !options.http2
        if let size = options.maxFileSize, size.byteCount > 0 { transfer.maximumBodyByteCount = size.byteCount }
        transfer.redirects.follows = options.location || options.locationTrusted || options.follow
        // (The last of them counts; `Arguments` has dropped the others.)
        transfer.redirects.dropsCustomMethod = options.follow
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
        request.acceptsTransferCompression = options.transferCompressed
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
        for line in options.headers { try addHeader(line, "-H", to: &request.headers) }
        try prepareCookies(&request)
        // A token comes before a name and password.
        if let bearer = options.bearer, !bearer.isEmpty { request.bearer = SecretBytes(bearer) }
        if let user = options.user, user != ":" { request.credentials = try credentials(user, whose: "host") }
        request.signing = options.signing.map { [UInt8]($0.utf8) }
        if options.anyAuthentication {
            request.schemes = .any
        } else {
            var schemes: AuthenticationSchemes = options.basic ? .basic : []
            if options.digest { schemes.insert(.digest) }
            if options.bearer != nil { schemes.insert(.bearer) }
            // (Signed, it says who asks already.)
            if options.signing != nil { request.schemes = [] } else if !schemes.isEmpty { request.schemes = schemes }
        }
        if options.netrc || options.netrcOptional || options.netrcFile != nil {
            let path = options.netrcFile.map { [UInt8]($0.utf8) } ?? Self.environment("NETRC") ?? (Self.environment("HOME") ?? []) + [UInt8]("/.netrc".utf8)
            request.netrc = NetrcOptions(path: path, isOptional: options.netrcOptional)
        }
        if let range = options.range {
            // A start alone is to the end (curl warns, and does as it's meant).
            request.range = [UInt8](range.utf8)
            if !range.utf8.contains(UInt8(ascii: "-")) {
                messages.warning("A specified range MUST include at least one dash (-). Appending one for you")
                request.range.append(UInt8(ascii: "-"))
            }
        }
        if let text = options.timeCondition { prepareCondition(text, &request) }
        if let path = options.etagCompare { prepareETag(path, &request) }
        for value in options.urlQuery {
            var data = QueryData()
            do { try data.append([UInt8](value.utf8)) } catch { throw unreadable("--url-query", error.path) }
            append(data.bytes ?? [], toQuery: &query)
        }
        try prepareBody(&request)
        transfer.request = request
    }

    /// `-z`: a date, or a file whose date it is.
    private func prepareCondition(_ text: String, _ request: inout RequestOptions) {
        var bytes = [UInt8](text.utf8), wantsOlder = false, isExact = false
        switch bytes.first {
        case UInt8(ascii: "+"): bytes.removeFirst()
        case UInt8(ascii: "-"):
            wantsOlder = true
            bytes.removeFirst()
        case UInt8(ascii: "="):
            isExact = true
            bytes.removeFirst()
        default: break
        }
        var time = LooseDate.parse(bytes)
        if time == nil {
            var information = stat()
            // Unsafe: `stat` fills the structure. Safe: it's one of its own.
            if unsafe FileIO.withPath(bytes, { unsafe stat($0, &information) }) == 0 {
                time = information.st_mtimespec.tv_sec
            } else {
                messages.warning("Failed to get filetime: \(errorText(errno))")
                messages.warning("Illegal date format for -z, --time-cond (and not a filename). Disabling time condition. See curl_getdate(3) for valid date syntax.")
            }
        }
        guard let time else { return }
        timeCondition = TimeCondition(time: time, wantsOlder: wantsOlder, isExact: isExact)
        // (A header of the user's own takes its place.)
        if !request.hasHeader(named: timeCondition!.name) { request.condition = timeCondition!.line }
    }

    /// `--etag-compare`: the file's text, without its line ends, or an empty ETag, which nothing has.
    private func prepareETag(_ path: String, _ request: inout RequestOptions) {
        let read = contents(of: [UInt8](path.utf8))
        if read == nil { messages.warning("Failed to open \(path): \(errorText(errno))") }
        let text = read ?? [], tag = text.isEmpty ? [0x22, 0x22] : text.filter { $0 != 0x0A && $0 != 0x0D && $0 != 0 }
        request.headers.append(CustomHeader([UInt8]("If-None-Match: ".utf8) + tag)!)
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

    private func addHeader(_ text: String, _ option: String, to headers: inout [CustomHeader]) throws(TransferError) {
        let line = [UInt8](text.utf8)
        guard line.first == UInt8(ascii: "@") else {
            if let header = CustomHeader(line) { headers.append(header) }
            return
        }
        guard let text = contents(of: Array(line.dropFirst())) else {
            throw unreadable(option, String(decoding: line.dropFirst(), as: UTF8.self))
        }
        for var line in text.split(separator: 0x0A) {
            if line.last == 0x0D { line.removeLast() }
            // Comments, as in curl's files.
            guard line.first != UInt8(ascii: "#"), let header = CustomHeader(Array(line)) else { continue }
            headers.append(header)
        }
    }

    private func prepareCookies(_ request: inout RequestOptions) throws(TransferError) {
        for value in options.cookies {
            // Without a `=` it names a file of cookies.
            guard value.utf8.contains(UInt8(ascii: "=")) else {
                if client.jar == nil { client.jar = CookieJar(dropsSessionCookies: options.junkSessionCookies) }
                if client.jar!.load(path: [UInt8](value.utf8), now: Int(Timestamp.now.seconds)) != .loaded, messages.isVerbose {
                    messages.trace?.note("WARNING: failed to open cookie file \"\(value)\"")
                }
                continue
            }
            if !request.cookies.isEmpty { request.cookies.append(contentsOf: "; ".utf8) }
            request.cookies.append(contentsOf: value.utf8)
        }
        if options.cookieJar != nil, client.jar == nil { client.jar = CookieJar(dropsSessionCookies: options.junkSessionCookies) }
    }

    /// `user:password`, the password asked for when it isn't there.
    private func credentials(_ text: String, whose: String) throws(TransferError) -> Credentials {
        if let credentials = Credentials(text) { return credentials }
        var buffer = [CChar](repeating: 0, count: 1024)
        // (What was typed is nowhere else.)
        defer { secureZero(&buffer) }
        // Unsafe: `readpassphrase` fills the buffer with a C string. Safe: it's given the buffer's size.
        let read = buffer.withUnsafeMutableBufferPointer { buffer in
            unsafe readpassphrase("Enter \(whose) password for user '\(text)':", buffer.baseAddress!, buffer.count, RPP_ECHO_OFF) != nil
        }
        guard read else { throw Self.usage("Failed to read the password") }
        let byteCount = buffer.firstIndex(of: 0) ?? buffer.count
        return Credentials(user: [UInt8](text.utf8), password: SecretBytes(copying: buffer.span.bytes.extracting(first: byteCount)))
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
        let descriptor = FileIO.open(path, O_RDONLY)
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
        connection.keepaliveCount = Int32(clamping: options.keepaliveCount ?? 0)
        if let name = options.trafficClass {
            guard let value = ConnectionOptions.trafficClass([UInt8](name.utf8)) else { throw Self.usage("option --ip-tos: \(name.utf8.allSatisfy(\.isASCIIDigit) ? "too large number" : "expected a proper numerical parameter")") }
            connection.trafficClass = value
        }
        if let address = options.announcedAddress { connection.announcement = ClientAnnouncement(address: [UInt8](address.utf8)) } else if options.announces {
            connection.announcement = ClientAnnouncement()
        }
        if let text = options.nameService, !text.isEmpty {
            let whole = text.contains("://") ? text : "https://\(text)"
            guard let url = try? HTTPURL(parsing: Array(whole.utf8).span.bytes) else { throw TransferError(.malformedURL, "The URL of --doh-url isn't one: '\(text)'") }
            connection.nameService = NameServiceOptions(url: url)
            connection.nameService!.verifies = !options.trustsAnyNameService
            connection.nameService!.asksStatus = options.asksNameServiceStatus
        }
        if options.interface != nil || options.localPort != nil {
            var end = LocalEnd()
            if let ports = options.localPort, !end.setPorts([UInt8](ports.utf8)) { throw Self.usage("option --local-port: is badly used here") }
            if let interface = options.interface, !end.setInterface([UInt8](interface.utf8)) { throw TransferError(.badArgument, "setopt 0x274e got bad argument") }
            connection.localEnd = end
        }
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
        transfer.schemes = try Self.schemes(options.schemes, "--proto", messages)
        transfer.redirectSchemes = try Self.schemes(options.redirectSchemes, "--proto-redir", messages)
        transfer.refusesUserInfo = options.disallowsUserName
        if let rate = options.rateLimit?.byteCount {
            transfer.pacing.maximumDownloadRate = rate
            transfer.pacing.maximumUploadRate = rate
        }
        if let limit = options.speedLimit, limit < 0 { throw Self.usage("option -Y: expected a positive numerical parameter") }
        if let time = options.speedTime, time < 0 { throw Self.usage("option -y: expected a positive numerical parameter") }
        if options.speedLimit != nil || options.speedTime != nil {
            transfer.pacing.minimumRate = options.speedLimit ?? 1
            transfer.pacing.slowSeconds = Swift.min(options.speedTime ?? 30, 1 << 30)
        }
        transfer.tls.verifies = !options.insecure
        transfer.tls.offersProtocols = !options.noALPN
        transfer.tls.keepsSessions = !options.noSessions
        transfer.sendsEarlyData = options.earlyData
        if options.tls1_3 { transfer.tls.minimumVersion = .tls1_3 }
        switch options.newestTLS {
        case nil, "default", "1.3": break
        case "1.2": transfer.tls.maximumVersion = .tls1_2
        case "1.1": transfer.tls.maximumVersion = .tls1_1
        case "1.0": transfer.tls.maximumVersion = .tls1_0
        default: throw Self.usage("option --tls-max: is badly used here")
        }
        // (curl names whichever came last.)
        guard transfer.tls.maximumVersion >= options.oldestTLS?.version ?? .tls1_0 else {
            throw Self.usage("--tls-max set lower than minimum accepted version\nswurl: option --tls-max: is badly used here")
        }
        transfer.tls.offersHTTP2 = options.version != .http1_0 && options.version != .http1_1
        transfer.http3 = options.version == .http3 ? .preferred : options.version == .http3Only ? .only : .never
        transfer.assumesHTTP2 = options.version == .priorKnowledge
        if options.caCertificates != nil || options.caDirectory != nil {
            if let path = options.caCertificates { transfer.tls.rootFiles = [[UInt8](path.utf8)] }
            if let path = options.caDirectory { transfer.tls.rootDirectories = [[UInt8](path.utf8)] }
        } else if let path = Self.environment("CURL_CA_BUNDLE") {
            transfer.tls.rootFiles = [path]
        } else {
            if let path = Self.environment("SSL_CERT_FILE") { transfer.tls.rootFiles = [path] }
            if let path = Self.environment("SSL_CERT_DIR") { transfer.tls.rootDirectories = [path] }
        }
        transfer.tls.asksSystem = options.caNative
        transfer.tls.asksStatus = options.asksStatus
        transfer.tls.revocationFile = options.revocationLists.map { [UInt8]($0.utf8) }
        transfer.tls.clientCertificate = Self.clientCertificate(
            options.certificate, options.certificateType, key: options.privateKey, options.privateKeyType, password: options.keyPassword
        )
        transfer.tls.choices.ciphers = options.ciphers.map { [UInt8]($0.utf8) }
        transfer.tls.choices.suites = options.cipherSuites.map { [UInt8]($0.utf8) }
        transfer.tls.choices.groups = options.curves.map { [UInt8]($0.utf8) }
        transfer.tls.choices.signatures = options.signatures.map { [UInt8]($0.utf8) }
        if let key = options.pinnedKey { transfer.tls.pinnedKey = [UInt8](key.utf8) }
        var proxies = ProxySettings()
        if let text = options.proxy {
            // For every URL; an empty one is for none, whatever the environment says.
            if !text.isEmpty { proxies.plain = try proxy([UInt8](text.utf8)) }
            proxies.secure = proxies.plain
        } else {
            // (HTTP_PROXY isn't read, as curl doesn't: a CGI program gets it from its caller.)
            let every = Self.environment("all_proxy") ?? Self.environment("ALL_PROXY")
            if let text = Self.environment("http_proxy") ?? every { proxies.plain = try proxy(text) }
            let secure = Self.environment("https_proxy") ?? Self.environment("HTTPS_PROXY") ?? every
            if let text = secure { proxies.secure = try proxy(text) }
        }
        if let text = options.preproxy {
            proxies.first = try proxy([UInt8](text.utf8), isFirst: true)
            if proxies.plain?.kind.isSocks ?? false || proxies.secure?.kind.isSocks ?? false {
                let name = options.proxy.map { String($0.split(separator: "\u{0}").last ?? "") } ?? ""
                throw TransferError(.couldNotResolveProxy, "Having a SOCKS pre-proxy and proxy is not supported with '\(name)'")
            }
        }
        guard proxies.plain != nil || proxies.secure != nil || proxies.first != nil else { return }
        proxies.bypassed = options.noProxy.map { [UInt8]($0.utf8) } ?? Self.environment("no_proxy") ?? Self.environment("NO_PROXY") ?? []
        transfer.proxies = proxies
    }

    private static func withoutBrackets(_ text: ArraySlice<UInt8>) -> [UInt8] {
        [UInt8](copying: HTTPHost.withoutBrackets(Array(text).span.bytes))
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

    /// - Parameter isFirst: It's `--preproxy`'s, which speaks SOCKS.
    private func proxy(_ given: [UInt8], isFirst: Bool = false) throws(TransferError) -> ProxyOptions {
        var kind = isFirst ? ProxyOptions.Kind.socks4 : .http, text = given[...]
        // The option it came by says what it speaks, unless it does itself.
        if text.first == 0, let end = text.dropFirst().firstIndex(of: 0) {
            kind = switch String(decoding: text[1..<end], as: UTF8.self) {
            case "socks4": .socks4
            case "socks4a": .socks4a
            case "socks5": .socks5
            case "socks5-hostname": .socks5Hostname
            default: .http1_0
            }
            text = text[(end + 1)...]
        }
        let name = String(decoding: text, as: UTF8.self)
        if let range = text.firstRange(of: "://".utf8) {
            switch String(decoding: text[..<range.lowerBound], as: UTF8.self).lowercased() {
            case "http": if kind != .http1_0 { kind = .http }
            case "socks", "socks4": kind = .socks4
            case "socks4a": kind = .socks4a
            case "socks5": kind = .socks5
            case "socks5h": kind = .socks5Hostname
            case "https": kind = .https
            default: throw TransferError(.couldNotConnect, "Unsupported proxy scheme for '\(name)'")
            }
            text = text[range.upperBound...]
        }
        if isFirst, !kind.isSocks { throw TransferError(.couldNotResolveProxy, "Unsupported pre-proxy type for '\(name)'") }
        let withPort: HTTPURL
        do {
            let whole = [UInt8]("http://".utf8) + text, url = try HTTPURL(parsing: whole.span.bytes)
            if url.hasExplicitPort {
                withPort = url
            } else {
                // Without a port, curl's proxies are on 1080, `https` ones on 443.
                let end = text.firstIndex(of: UInt8(ascii: "/")) ?? text.endIndex
                let whole = [UInt8]("http://".utf8) + text[..<end] + [UInt8]((kind == .https ? ":443" : ":1080").utf8) + text[end...]
                withPort = try HTTPURL(parsing: whole.span.bytes)
            }
        } catch {
            throw TransferError(.couldNotResolveProxy, "Unsupported proxy syntax in '\(name)': \(error.curlDescription)")
        }
        var credentials = Credentials(in: withPort)
        if credentials == nil, !isFirst, let user = options.proxyUser {
            credentials = Credentials(user) ?? Credentials(user: [UInt8](user.utf8), password: SecretBytes(copying: RawSpan()))
        }
        var proxy = ProxyOptions(url: withPort, credentials: credentials, schemes: options.proxyAnyAuthentication ? .any : options.proxyDigest ? .digest : .basic)
        proxy.kind = kind
        proxy.tunnels = options.proxyTunnel
        if kind == .https { proxy.tls = proxyTLS() }
        for line in options.proxyHeaders { try addHeader(line, "--proxy-header", to: &proxy.headers) }
        return proxy
    }

    /// How an `https` proxy is judged: by options of its own, with nothing from the environment.
    private func proxyTLS() -> TLSOptions {
        var tls = TLSOptions()
        // (`--no-alpn` and `--http1.1` are the server's affair.)
        tls.offersHTTP2 = options.proxyHTTP2
        tls.verifies = !options.proxyInsecure
        if let path = options.proxyCACertificates { tls.rootFiles = [[UInt8](path.utf8)] }
        // (The server's folder serves for both, as curl has it.)
        if let path = options.proxyCADirectory ?? options.caDirectory { tls.rootDirectories = [[UInt8](path.utf8)] }
        tls.asksSystem = options.proxyCANative
        // (The server's lists serve for both, as its folder does.)
        tls.revocationFile = (options.proxyRevocationLists ?? options.revocationLists).map { [UInt8]($0.utf8) }
        tls.clientCertificate = Self.clientCertificate(
            options.proxyCertificate, options.proxyCertificateType, key: options.proxyPrivateKey, options.proxyPrivateKeyType, password: options.proxyKeyPassword
        )
        tls.choices.ciphers = options.proxyCiphers.map { [UInt8]($0.utf8) }
        tls.choices.suites = options.proxyCipherSuites.map { [UInt8]($0.utf8) }
        if let key = options.proxyPinnedKey { tls.pinnedKey = [UInt8](key.utf8) }
        return tls
    }

    private static func clientCertificate(_ text: String?, _ type: String?, key: String?, _ keyType: String?, password keyPassword: String?) -> ClientCertificate? {
        guard let text else { return nil }
        let (file, password) = certificateFile([UInt8](text.utf8))
        var certificate = ClientCertificate(file: file)
        if let key { certificate.keyFile = [UInt8](key.utf8) }
        if let type { certificate.type = type }
        if let keyType { certificate.keyType = keyType }
        // (curl takes whichever came last; a password joined to the file is the likelier meant.)
        certificate.password = password ?? keyPassword.map(SecretBytes.init)
        return certificate
    }

    // MARK: The URLs

    /// Requests every URL.
    ///
    /// - Returns: The exit code: the last transfer's, as curl's.
    func run() -> Int32 {
        guard var list = transferList() else { return 2 }
        var code: Int32 = 0
        do {
            while let item = try list.next() {
                keepTransferRate()
                code = transferOne(item)
                if code != 0, options.failEarly { return code }
            }
        } catch {
            messages.error(error.code.rawValue, error.message)
            return error.code.rawValue
        }
        return code
    }

    /// The transfers to make, or `nil` if the command line can't be, which is said.
    func transferList() -> TransferList? {
        let urls = options.allURLs
        if urls.count > 1, options.etagCompare != nil || options.etagSave != nil {
            messages.error("The etag options only work on a single URL\nswurl: option \(urls[1]): is badly used here\nswurl: try 'swurl --help' for more information")
            return nil
        }
        guard !urls.isEmpty else {
            messages.error(2, "no URL specified\nswurl: try 'swurl --help' for more information")
            return nil
        }
        let list = TransferList(options, urls, outputList(), numberedFrom: number)
        if list.outputs.count > urls.count { messages.warning("Got more output options than URLs") }
        number += urls.count
        return list
    }

    /// `--rate`: waits until another transfer may start.
    private func keepTransferRate() {
        guard let rate = options.transferRate else { return }
        let time = now(), next = lastStart == 0 ? time : lastStart &+ rate.interval
        if next > time { sleep(nanoseconds: next &- time) }
        lastStart = now()
    }

    /// Where a URL's body goes, by the command line.
    enum OutputOption { case standard, remote, nothing, named([UInt8]) }

    /// One transfer the command line asks for.
    struct Item {
        var url: [UInt8]
        var output: OutputOption
        /// `-T`'s file.
        var upload: [UInt8]?
        /// What `#1` in the output's name stands for.
        var glob: URLGlob?
        /// `%{urlnum}`: the URL's place in the command line, one for all that it stands for.
        var number: Int
    }

    /// The command line's transfers in order: each URL, with each file its `-T` names, and each URL it stands for.
    struct TransferList {
        private let urls: [String], uploads: [String], isGlobbing: Bool, remoteNameAll: Bool, firstNumber: Int
        let outputs: [OutputOption]
        private var index = -1
        private var uploadGlob: URLGlob?, upload: [UInt8]?
        private var glob: URLGlob?
        /// The URL as it is, when it isn't a glob.
        private var plain: [UInt8]?

        /// Whether some of the responses go there.
        var writesToStandardOutput: Bool {
            outputs.count < urls.count && !remoteNameAll || outputs.contains {
                switch $0 {
                case .standard, .named([UInt8(ascii: "-")]): true
                default: false
                }
            }
        }

        init(_ options: Swurl, _ urls: [String], _ outputs: [OutputOption], numberedFrom number: Int) {
            self.urls = urls
            firstNumber = number
            self.outputs = outputs
            uploads = options.uploads
            isGlobbing = !options.globOff
            remoteNameAll = options.remoteNameAll
        }

        mutating func next() throws(URLGlobError) -> Item? {
            while true {
                if let url = plain ?? glob?.next() {
                    plain = nil
                    let output = index < outputs.count ? outputs[index] : remoteNameAll ? .remote : .standard
                    return Item(url: url, output: output, upload: upload, glob: glob, number: firstNumber + index)
                }
                // The same URL with the next file, or the next URL with its first.
                if let next = uploadGlob?.next() { upload = next } else {
                    index += 1
                    guard index < urls.count else { return nil }
                    upload = index < uploads.count ? [UInt8](uploads[index].utf8) : nil
                    uploadGlob = nil
                    if let named = upload, isGlobbing {
                        uploadGlob = try URLGlob(named)
                        upload = uploadGlob!.next() ?? named
                    }
                }
                if isGlobbing { glob = try URLGlob([UInt8](urls[index].utf8)) } else { plain = [UInt8](urls[index].utf8) }
            }
        }
    }

    /// `-o` and `-O`, which are used up in the order given, one for each URL.
    private func outputList() -> [OutputOption] {
        options.outputs.map {
            // (No other value begins with a zero.)
            guard $0.value.first == 0 else { return .named($0.value) }
            return $0.value == [UInt8](Arguments.remoteName.utf8) ? .remote : .nothing
        }
    }

    // MARK: One URL

    private func transferOne(_ item: Item) -> Int32 {
        var info = TransferInfo()
        var fileName: [UInt8]?
        let etagFile: FileDescriptorOwner?
        // (Without its file there's no transfer to write about.)
        do throws(TransferError) { etagFile = try openETagFile() } catch {
            messages.error(error.message)
            return error.code.rawValue
        }
        do throws(TransferError) {
            if var prepared = try prepare(item, &fileName) {
                defer { prepared.closeUpload() }
                prepared.etagFile = etagFile
                var target = Output(prepared.destination, prepared.settings, messages)
                try perform(prepared.url, prepared.transfer, &target, &info)
                fileName = target.fileName
                complete(prepared, &target, &info)
            }
            finish(item.url, item.number, info, nil, fileName)
            return 0
        } catch {
            // `--fail-with-body` has its message, everything else is said here.
            messages.show(error)
            finish(item.url, item.number, info, error, fileName)
            return error.code.rawValue
        }
    }

    /// `--hsts`, `--alt-svc`, `-c`.
    private func saveKeptFiles() {
        guard keptFiles.hosts != nil || keptFiles.alternatives != nil || keptFiles.jar != nil else { return }
        let time = Int(Timestamp.now.seconds)
        if let hosts = client.strictHosts { keptFiles.hosts?.save(hosts, now: time) }
        if let alternatives = client.alternatives { keptFiles.alternatives?.save(alternatives, now: time) }
        if let jar = client.jar { keptFiles.jar?.save(jar, now: time) }
    }

    /// `-w`, and the files that go with every transfer.
    func finish(_ url: [UInt8], _ number: Int, _ info: TransferInfo, _ error: TransferError?, _ fileName: [UInt8]?) {
        saveKeptFiles()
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
                let descriptor = FileIO.open(name, O_WRONLY | O_CREAT | (appends ? O_APPEND : O_TRUNC))
                if descriptor >= 0 {
                    writeAll(descriptor, segment.bytes)
                    close(descriptor)
                } else {
                    writeAll(STDOUT_FILENO, segment.bytes)
                }
            }
        }
    }

    /// A transfer that's ready to go: what's asked for, and where the answer goes.
    struct Prepared: ~Copyable {
        var url: HTTPURL
        var transfer: TransferOptions
        var destination: Output.Destination
        var settings: Output.Settings
        /// Whether the body is a file opened for it (`-T`).
        var ownsUpload: Bool
        /// `--etag-save`'s file.
        var etagFile: FileDescriptorOwner?

        func closeUpload() { if ownsUpload { Session.closeFile(of: transfer.request.body) } }
    }

    private static func closeFile(of body: RequestBody) {
        switch body {
        case let .file(descriptor, _, _): close(descriptor)
        case let .stream(descriptor) where descriptor != STDIN_FILENO: close(descriptor)
        default: break
        }
    }

    /// Opens what one transfer sends, and settles where its response goes.
    ///
    /// - Returns: `nil` if there's nothing to do (`--skip-existing`).
    func prepare(_ item: Item, _ fileName: inout [UInt8]?) throws(TransferError) -> Prepared? {
        var url = try parse(item.url)
        var transfer = transfer
        let output = item.output
        if let upload = item.upload { try prepareUpload(upload, &url, &transfer.request) }
        var isPrepared = false
        defer { if !isPrepared, item.upload != nil { Self.closeFile(of: transfer.request.body) } }
        if !query.isEmpty { url = try adding(query, to: url) }

        var settings = manners.settings
        let destination = try destination(output, url, item.glob, settings.directory)
        if case let .file(path) = destination {
            fileName = path
            if manners.skipsExisting, FileIO.exists(path) {
                messages.note("skips transfer, \"\(String(decoding: path, as: UTF8.self))\" exists locally")
                return nil
            }
        }
        settings.trace = messages.trace?.numbered(item.number)
        transfer.sentBody = messages.trace?.style == .plain ? nil : settings.trace
        if case .remote = output { settings.takesServerName = manners.takesServerName }
        settings.resumeOffset = try resumeOffset(destination)
        if settings.resumeOffset > 0, transfer.request.kind == .post || transfer.request.kind == .put {
            throw TransferError(.badArgument, "HTTP upload cannot be resumed")
        }
        // (Changed, the options are this transfer's own.)
        if settings.resumeOffset > 0 { transfer.request.resumeOffset = settings.resumeOffset }

        // The terminal: no binary, no progress over the body.
        let isStandard = if case .standardOutput = destination { true } else { false }
        let isSilent = manners.isSilent, showsBar = manners.showsBar, hidesMeter = manners.hidesMeter
        if isStandard, !isSilent || settings.showsHeaders { settings.guardsTerminal = isTerminal() }
        settings.stylesHeaders = settings.guardsTerminal && !manners.hidesStyles && settings.showsHeaders
        let asksForTerminal = if case .named([UInt8(ascii: "-")]) = output { true } else { false }
        if !hidesMeter || showsBar, !isSilent, !settings.guardsTerminal {
            if showsBar { settings.showsBar = true } else { settings.showsMeter = true }
        }
        if asksForTerminal { settings.guardsTerminal = false }
        transfer.reportsProgress = settings.showsBar || settings.showsMeter

        isPrepared = true
        return Prepared(url: url, transfer: transfer, destination: destination, settings: settings, ownsUpload: item.upload != nil)
    }

    /// What's written beside a response that's there.
    func complete(_ prepared: borrowing Prepared, _ target: inout Output, _ info: inout TransferInfo) {
        if manners.setsAttributes { target.describeFile(prepared.url, referer: prepared.transfer.request.referer, type: info.contentType) }
        if let etag = target.etag { Self.save(etag, to: prepared.etagFile) }
        if target.isUnmodified { info.status = 304 }
    }

    /// `--etag-save`'s file. What it has stays until there's an ETag to put in its place.
    func openETagFile() throws(TransferError) -> FileDescriptorOwner? {
        guard let bytes = manners.etagSave else { return nil }
        if bytes == [UInt8(ascii: "-")] { return FileDescriptorOwner(borrowing: STDOUT_FILENO) }
        guard !manners.createsDirectories || createDirectories(of: bytes), let file = try? FileDescriptorOwner(opening: bytes, O_WRONLY | O_CREAT) else {
            messages.warning("Failed creating file for saving etags: \"\(String(decoding: bytes, as: UTF8.self))\". Skip this transfer")
            throw TransferError(.readError, "no transfer performed")
        }
        return file
    }

    private static func save(_ etag: [UInt8], to file: borrowing FileDescriptorOwner?) {
        switch file {
        case let .some(file):
            if file.isOwned { ftruncate(file.descriptor, 0) }
            writeAll(file.descriptor, etag + [0x0A])
        case .none: break
        }
    }

    private func parse(_ text: [UInt8]) throws(TransferError) -> HTTPURL {
        var text = text
        if let scheme = manners.defaultScheme, HTTPURL.scheme(of: text.span.bytes) == nil { text = scheme + text }
        do {
            return try HTTPURL(parsing: text.span.bytes, options: manners.parsing)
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
        do { return try HTTPURL(parsing: text.span.bytes, options: manners.parsing) } catch { throw TransferError(.malformedURL, "URL rejected: \(error.curlDescription)") }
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
            HTTPPercentEncoding.append(name.span.bytes, to: &encoded)
            do { url = try url.resolving(encoded.span.bytes) } catch { throw TransferError(.malformedURL, "URL rejected: \(error.curlDescription)") }
        }
        let descriptor = FileIO.open(path, O_RDONLY)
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
        case .nothing: return .nothing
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
        guard let text = manners.continueAt else { return 0 }
        if text == "-" {
            guard case let .file(path) = destination else { return 0 }
            var information = stat()
            // Unsafe: `stat` fills the structure. Safe: it's one of its own.
            return unsafe FileIO.withPath(path) { unsafe stat($0, &information) } == 0 ? Int(information.st_size) : 0
        }
        guard let offset = Int(text), offset >= 0 else { throw Self.usage("option -C: expected a proper numerical parameter") }
        return offset
    }

    func isTerminal() -> Bool {
        if let standardOutputIsTerminal { return standardOutputIsTerminal }
        let answer = isatty(STDOUT_FILENO) == 1
        standardOutputIsTerminal = answer
        return answer
    }

    // MARK: Tries

    /// The tries a transfer has left.
    struct Tries {
        private let start = now()
        private var remaining: Int
        private var delay: UInt64
        private let growsDelay: Bool

        init(_ session: Session) {
            remaining = session.manners.retryCount
            delay = session.manners.retryDelay
            growsDelay = delay == 0
            if growsDelay { delay = 1_000_000_000 }
        }

        /// Whether a try that ended is worth repeating, which is said.
        ///
        /// - Returns: How long to wait before it; `nil` if that was the last.
        mutating func next(after failure: TransferError?, _ info: TransferInfo, _ output: inout Output, _ session: Session) -> UInt64? {
            guard remaining > 0, let reason = session.passingProblem(failure, info.status) else { return nil }
            let messages = session.messages
            let code = failure?.code ?? (session.manners.failsWithBody && info.status >= 400 ? .httpError : nil)
            var wait = delay
            let asked = output.retryDelay(unixTime: Int(Timestamp.now.seconds))
            // At most what curl waits, 49 days: a server's number can be any.
            if asked > 0 { wait = UInt64(Swift.min(asked, Int(UInt32.max) / 1000)) * 1_000_000_000 }
            let elapsed = now() - start
            let limit = session.manners.retryTime
            if limit > 0, elapsed < limit, asked > 0, wait > limit - elapsed {
                messages.warning("The Retry-After: time would make this command line exceed the maximum allowed time for retries.")
                return nil
            }
            guard limit == 0 || elapsed < limit else { return nil }
            if let code { messages.error(code.rawValue, failure?.message ?? "The requested URL returned error: \(info.status)") }
            let seconds = wait / 1_000_000_000, milliseconds = wait / 1_000_000 % 1000
            let fraction = milliseconds == 0 ? "" : "." + String(1000 + milliseconds).dropFirst()
            messages.warning("Problem \(reason). Retrying in \(seconds)\(fraction) second\(wait == 1_000_000_000 ? "" : "s"). \(remaining) retr\(remaining > 1 ? "ies" : "y") left.")
            remaining -= 1
            output.startOver()
            if growsDelay { delay = Swift.min(delay * 2, 600_000_000_000) }
            return wait
        }
    }

    private func perform(_ url: HTTPURL, _ transfer: TransferOptions, _ output: inout Output, _ info: inout TransferInfo) throws(TransferError) {
        var tries = Tries(self)
        while true {
            var failure: TransferError?
            let retries = info.retryCount
            info = TransferInfo()
            info.retryCount = retries
            do throws(TransferError) { try client.perform(url, transfer, handler: &output, info: &info) } catch { failure = error }
            if info.ended == 0 || failure != nil { info.ended = now() }
            output.endProgress(info)
            if let wait = tries.next(after: failure, info, &output, self) {
                sleep(nanoseconds: wait)
                info.retryCount += 1
                continue
            }
            return try conclude(failure, info, &output)
        }
    }

    /// What the last try came to, once its output is as it should be.
    func conclude(_ failure: TransferError?, _ info: TransferInfo, _ output: inout Output) throws(TransferError) {
        if let failure {
            if manners.removesOnError { output.removeFile() }
            throw failure
        }
        try output.succeed()
        if manners.failsWithBody, info.status >= 400 { throw TransferError(.httpError, "The requested URL returned error: \(info.status)") }
    }

    /// Why a try may be worth repeating, in curl's words; `nil` if it isn't.
    private func passingProblem(_ failure: TransferError?, _ status: Int) -> String? {
        if let failure {
            switch failure.code {
            case .timedOut, .couldNotResolveHost, .couldNotResolveProxy: return ": timeout"
            case .couldNotConnect where manners.retriesRefused && failure.systemError == ECONNREFUSED: return ": connection refused"
            case .httpError: break
            default: return manners.retriesAll ? "(retrying all errors)" : nil
            }
        }
        switch status {
        case 408, 429, 500, 502, 503, 504, 522, 524: return ": HTTP error"
        default: return failure != nil && manners.retriesAll ? "(retrying all errors)" : nil
        }
    }

    private func sleep(nanoseconds: UInt64) {
        let deadline = Deadline(after: nanoseconds, from: now())
        // (Without descriptors it only waits; a signal ends the wait early.)
        while deadline.pollTimeout > 0 { poll(nil, 0, deadline.pollTimeout) }
    }
}

extension SecretBytes {
    /// An option's text. (Its own bytes stay: the command has them, a `String`, until it ends.)
    convenience init(_ text: String) {
        var bytes = [UInt8](text.utf8)
        self.init(clearing: &bytes)
    }
}

extension Credentials {
    /// `user:password`; `nil` without a colon.
    init?(_ text: String) {
        guard let colon = text.utf8.firstIndex(of: UInt8(ascii: ":")) else { return nil }
        self.init(user: [UInt8](text.utf8[..<colon]), password: SecretBytes(String(text[text.utf8.index(after: colon)...])))
    }
}
