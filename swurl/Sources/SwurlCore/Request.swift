internal import Bytes
public import BytesCrypto
public import HTTPBytes

/// A header given by the user (`-H`): the line as given, split.
public struct CustomHeader: Sendable {
    /// The whole line, as it's sent.
    public var line: [UInt8]
    /// How many of its first bytes are the name, without the blanks some write before the colon: a secret is one however it's spelled.
    public var nameByteCount: Int
    /// There are such blanks. The line is sent as it is, but doesn't replace swurl's own field of the name (nor does it in curl).
    public var hasBlankBeforeColon = false
    /// What the line does.
    public var kind: Kind

    public enum Kind: Sendable {
        /// `Name: value`: sent, instead of swurl's own field of that name.
        case field
        /// `Name:`: nothing sent, swurl's own field neither.
        case removal
        /// `Name;`: sent as `Name:`, with no value.
        case empty
    }

    /// Whether it says who's asking, however it's spelled: also one with a blank before its colon, which replaces nothing, is sent.
    var hasCredentials: Bool {
        // (A copy of the reference: a span can't borrow a property.)
        let line = line, name = line.span.bytes.extracting(first: nameByteCount)
        return name.equalsIgnoringASCIICase("authorization") || name.equalsIgnoringASCIICase("proxy-authorization")
    }

    /// Whether any of them does.
    static func haveCredentials(_ headers: [CustomHeader]) -> Bool { headers.contains(where: \.hasCredentials) }

    /// `nil` for a line without a `:` or `;` (curl ignores it).
    public init?(_ line: [UInt8]) {
        guard let separator = line.firstIndex(where: { $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ";") }) else { return nil }
        let isBlank = line[(separator + 1)...].allSatisfy(\.isASCIIBlank)
        if line[separator] == UInt8(ascii: ":") {
            kind = isBlank ? .removal : .field
        } else {
            guard isBlank else { return nil }
            kind = .empty
        }
        self.line = line
        nameByteCount = line[..<separator].lastIndex { $0 != 0x20 && $0 != 0x09 }.map { $0 + 1 } ?? 0
        hasBlankBeforeColon = nameByteCount < separator
    }

    /// A header of a name and a value, sent instead of swurl's own field of that name; without a value too, if it's empty.
    ///
    /// ```swift
    /// options.request.headers = [CustomHeader("Accept", "application/json")!]
    /// ```
    ///
    /// `nil` for a name that isn't a token, and for a value with control characters but tabs, or with blanks at an end: nothing that could be another
    /// header, or another request.
    public init?(_ name: String, _ value: String) {
        let name = [UInt8](name.utf8), value = [UInt8](value.utf8)
        guard !name.isEmpty, !name.span.bytes.containsByte(where: HTTPCharacters.nonToken),
              HTTPFieldSectionValidator.isValidValue(value.span.bytes), !value.span.bytes.containsByte(where: HTTPCharacters.fieldValueStop) else { return nil }
        // (As `-H` says it: `Name:` alone would remove swurl's own.)
        kind = value.isEmpty ? .empty : .field
        line = value.isEmpty ? name + ";".utf8 : name + ": ".utf8 + value
        nameByteCount = name.count
    }

    /// Writes the line as it's sent, with its end.
    func append(to head: inout [UInt8]) {
        if kind == .empty {
            head.append(copying: line.span.bytes.extracting(first: nameByteCount))
            head.append(UInt8(ascii: ":"))
        } else {
            head.append(contentsOf: line)
        }
        head.append(0x0D)
        head.append(0x0A)
    }

    /// The first header of `name` (as curl looks for them).
    static func first(_ name: StaticString, in headers: [CustomHeader]) -> CustomHeader? {
        // (Without holding each header on the way: ten names are asked for in every request's head, and most headers differ in their names' length.)
        for index in headers.indices where headers[index].nameByteCount == name.utf8CodeUnitCount && !headers[index].hasBlankBeforeColon {
            let line = headers[index].line
            if line.span.bytes.extracting(first: name.utf8CodeUnitCount).equalsIgnoringASCIICase(name.bytes) { return headers[index] }
        }
        return nil
    }
}

/// A request's body.
public enum RequestBody: Sendable {
    case none
    /// Bytes in memory (`-d`).
    case bytes([UInt8])
    /// `count` bytes of an open file from `offset`, sent without being read into the process (`-T FILE`,
    /// `--data-binary @FILE`).
    case file(descriptor: Int32, offset: Int, count: Int)
    /// A descriptor read to its end, its size unknown: chunked (`-T -`).
    case stream(descriptor: Int32)
    /// A form (`-F`): text and files.
    case multipart(MultipartBody)
    /// Bytes that are made on the way, by the caller's own code (``AsyncBody`` for those that tasks write). Of a size that's known the server is told, and any
    /// other is an error; without one the body is chunked.
    case source(any BodySource, byteCount: Int?)

    /// Its size, or `nil` when unknown.
    public var byteCount: Int? {
        switch self {
        case .none: 0
        case let .bytes(bytes): bytes.count
        case let .file(_, _, count): count
        case .stream: nil
        case let .multipart(form): form.byteCount
        case let .source(_, byteCount): byteCount.map { Swift.max($0, 0) }
        }
    }
}

/// What curl calls the request's kind: it decides the default method and how redirects change it.
public enum RequestKind: Sendable, Equatable {
    case get, head, post, put
    /// Any other, by its name (``RequestOptions/method``). A redirect with a 303 makes a GET of it, and no other.
    case other

    /// Whether the server is told of a body: these two always have one, if it's empty, and any other if there is one.
    func hasBody(_ body: RequestBody) -> Bool {
        if self == .post || self == .put { return true }
        if case .none = body { return false }
        return true
    }
}

/// Everything about the request but where it goes: what stays the same across redirects, unless a redirect's rules say
/// otherwise.
public struct RequestOptions: Sendable {
    /// What the request is. It's said by ``method``, too: whichever is said last counts.
    public var kind: RequestKind {
        get { commandKind }
        set { (commandKind, customMethod) = (newValue, nil) }
    }

    /// The same, which leaves ``customMethod`` as it is: a command's `-X` is another word for what its other options make of it, in any order.
    package var commandKind = RequestKind.get
    /// `-X`: sent instead of the kind's method, on every redirect too. (The command's alone, which sends what it's told: everybody else has ``method``.)
    package var customMethod: [UInt8]?
    /// The method: how the request is made, and how redirects change it, goes by it.
    ///
    /// ```swift
    /// options.request.method = .delete
    /// ```
    ///
    /// A body (``body``) goes with any of them, a GET too, though few servers look at one there. CONNECT isn't for requests: one is refused (``TransferErrorCode/badArgument``).
    public var method: HTTPMethod {
        get {
            if let customMethod, let method = HTTPMethod(customMethod.span.bytes) { return method }
            return switch kind {
            case .get, .other: .get
            case .head: .head
            case .post: .post
            case .put: .put
            }
        }
        set {
            customMethod = nil
            switch newValue {
            case .get: kind = .get
            case .head: kind = .head
            case .post: kind = .post
            case .put: kind = .put
            default:
                kind = .other
                customMethod = newValue.withBytes { [UInt8](copying: $0) }
            }
        }
    }

    public var version = HTTPVersion.http1_1
    public var headers: [CustomHeader] = [] {
        didSet { headersHaveCredentials = CustomHeader.haveCredentials(headers) }
    }

    /// Whether one of ``headers`` says who's asking: every request asks, so they are looked at once.
    private(set) var headersHaveCredentials = false
    public var body = RequestBody.none
    /// The body's `Content-Type`, unless ``headers`` have one; `nil` sends none. (A form's (``RequestBody/multipart(_:)``) has its own.)
    public var contentType: String?
    public var userAgent: [UInt8] = []
    public var referer: [UInt8] = []
    /// `;auto` in `-e`: a redirect's referer is the URL it came from.
    public var refersAutomatically = false
    /// `-b NAME=VALUE`, sent as given.
    public var cookies: [UInt8] = []
    /// `-u`.
    public var credentials: Credentials?
    /// `--oauth2-bearer`'s token. It's used if ``schemes`` have ``AuthenticationSchemes/bearer``: ``setBearerToken(_:)`` sees to both.
    public var bearer: SecretBytes?
    /// The ways of saying who's asking that may be used: one alone at once, more once the server has said which it takes.
    public var schemes = AuthenticationSchemes.basic
    /// `--service-name`, `--delegation`: for ``AuthenticationSchemes/negotiate``.
    public var negotiation = NegotiationOptions()
    /// `--aws-sigv4`: the request is signed instead, by this provider, region, and service (empty for Amazon's).
    public var signing: [UInt8]?
    /// Where credentials are looked up for each host, if anywhere.
    public var netrc: NetrcOptions?
    /// `-r`: the value after `bytes=`; empty for none.
    public var range: [UInt8] = []
    /// `-C`: where the download goes on from, or 0.
    public var resumeOffset = 0
    /// `--compressed`.
    public var acceptsCompression = false
    /// `--tr-encoding`: for the way only, which HTTP/2 and HTTP/3 have no word for.
    public var acceptsTransferCompression = false
    /// `-z`: the whole field (`If-Modified-Since: …`), without its CR LF; empty for none.
    public var condition: [UInt8] = []
    /// `--request-target`: sent instead of the URL's path and query.
    public var target: [UInt8]?
    /// `--expect100-timeout`: how long the server is waited for before the body goes out all the same; `nil` for as long as it takes.
    public var expectTimeout: Duration? = .seconds(1)

    public init() {}

    /// The header the user gave for `name` (the first, as curl), which replaces swurl's own.
    func header(_ name: StaticString) -> CustomHeader? { CustomHeader.first(name, in: headers) }
}

/// `-L` and its companions.
public struct RedirectOptions: Sendable {
    public var follows = false
    /// `--follow`: a request that a redirect turns into a GET is one, whatever `-X` says.
    public var dropsCustomMethod = false
    /// `--max-redirs`, or -1 for no limit.
    public var maximumCount = 50
    /// `--post301`, `--post302`, `--post303`: a POST stays one.
    public var keepsPost301 = false, keepsPost302 = false, keepsPost303 = false
    /// `--location-trusted`: credentials go wherever a redirect points.
    public var trustsEveryHost = false

    public init() {}
}

extension RequestHeadWriter {
    /// The body that goes with the head just written: none with a request that only asks what the server wants to know. One that was announced in chunks has the last of
    /// them in any case, or the server would take the next request on the connection for it.
    func sentBody(_ framing: RequestFraming) -> RequestBody {
        if !(authentication?.isProbe ?? false) { if case .none = body {} else { return body } }
        return framing.isChunked ? .bytes([]) : .none
    }
}

// MARK: - Said in text

public extension RequestOptions {
    /// Sends a field, in place of what ``headers`` have of that name and of swurl's own.
    ///
    /// ```swift
    /// try options.request.setHeader("Accept-Language", "de")
    /// try options.request.setHeader(.userAgent, nil)
    /// ```
    ///
    /// - Parameter value: `nil` sends none of that name. (The cookies of a ``CookieJar`` aren't looked at here: ``TransferOptions/usesCookies``.)
    /// - Throws: ``TransferErrorCode/badArgument`` for a name or a value that HTTP doesn't allow, and for the fields that say how a request is framed, or what its connection is for: those follow
    ///   from the body and the method.
    mutating func setHeader(_ name: String, _ value: String?) throws(TransferError) {
        let bytes = Array(name.utf8)
        let isFraming = (["content-length", "transfer-encoding", "connection", "keep-alive", "proxy-connection", "upgrade"] as [StaticString]).contains { bytes.span.bytes.equalsIgnoringASCIICase($0.bytes) }
        guard !isFraming else { throw TransferError(.badArgument, "\(name) follows from the request: it can't be set") }
        guard !bytes.isEmpty, !bytes.span.bytes.containsByte(where: HTTPCharacters.nonToken),
              let header = value.map({ CustomHeader(name, $0) }) ?? CustomHeader(bytes + [UInt8(ascii: ":")]) else {
            throw TransferError(.badArgument, "No field of a request's: \(name)")
        }
        let place = headers.firstIndex { $0.isNamed(bytes) }
        headers.removeAll { $0.isNamed(bytes) }
        headers.insert(header, at: place ?? headers.count)
    }

    /// The same of a field that HTTPBytes knows.
    mutating func setHeader(_ name: HTTPFieldName, _ value: String?) throws(TransferError) { try setHeader(String(decoding: name.canonicalBytes, as: UTF8.self), value) }

    /// Has a token say who's asking (RFC 6750), from the first request on: it's the only one of ``schemes`` then.
    ///
    /// - Throws: ``TransferErrorCode/badArgument`` for what's no token: with a blank, a control character, or beyond ASCII.
    mutating func setBearerToken(_ token: String) throws(TransferError) {
        let bytes = token.utf8Span.span.bytes
        guard bytes.byteCount > 0, !bytes.containsByte(where: HTTPCharacters.targetStop) else { throw TransferError(.badArgument, "No bearer token") }
        (bearer, schemes) = (SecretBytes(copying: bytes), .bearer)
    }

    /// Has a name and a password say who's asking, in the ways that ``schemes`` allow: Basic, unless they say something else.
    ///
    /// - Throws: ``TransferErrorCode/badArgument`` for a name with a colon, which ends it, or a control character.
    mutating func setCredentials(user: String, password: String) throws(TransferError) {
        let name = Array(user.utf8)
        guard !name.contains(UInt8(ascii: ":")), !name.span.bytes.containsByte(where: HTTPCharacters.controlOrDelete) else { throw TransferError(.badArgument, "No user's name") }
        credentials = Credentials(user: name, password: SecretBytes(copying: password.utf8Span.span.bytes))
        if schemes == .bearer { schemes = .basic }
    }

    /// As ``TransferOptions/checkText()``, of what's here.
    fileprivate func checkText() throws(TransferError) {
        func refuse(_ what: String) -> TransferError { .badText(what) }
        func isBad(_ text: [UInt8]) -> Bool { text.isBadInHead }
        if kind == .other, customMethod == nil { throw TransferError(.badArgument, "A request without a method").sent(false) }
        if let customMethod {
            guard let method = HTTPMethod(customMethod.span.bytes), method != .connect else { throw refuse("method") }
        }
        if isBad(userAgent) { throw refuse("user agent") }
        if isBad(referer) { throw refuse("referer") }
        if isBad(cookies) { throw refuse("cookie") }
        if isBad(range) { throw refuse("range") }
        if isBad(condition) { throw refuse("condition") }
        if let target, target.isEmpty || target.span.bytes.containsByte(where: HTTPCharacters.targetStop) { throw refuse("target") }
        if let contentType, contentType.utf8Span.span.bytes.containsByte(where: HTTPCharacters.fieldValueStop) { throw refuse("content type") }
        if let bearer, bearer.withBytes({ $0.containsByte(where: HTTPCharacters.targetStop) }) { throw refuse("bearer token") }
        if let credentials, isBad(credentials.user) { throw refuse("user's name") }
        if let signing, isBad(signing) { throw refuse("region or service to sign for") }
        if case let .multipart(form) = body, isBad(form.contentType) { throw refuse("form's type") }
        for header in headers where isBad(header.line) { throw refuse("field") }
    }
}

extension TransferOptions {
    /// Refuses text that would be another header, or another request, in any head that's sent: what a program puts here may come from anywhere. For the library's calls: a command's user types what
    /// they like.
    func checkText() throws(TransferError) {
        try request.checkText()
        guard !$proxies.isNone, let proxies else { return }
        for proxy in [proxies.plain, proxies.secure] {
            guard let proxy else { continue }
            if let credentials = proxy.credentials, credentials.user.isBadInHead { throw .badText("proxy's user") }
            for header in proxy.headers where header.line.isBadInHead { throw .badText("proxy's field") }
        }
    }
}

private extension [UInt8] {
    var isBadInHead: Bool { !isEmpty && span.bytes.containsByte(where: HTTPCharacters.fieldValueStop) }
}

private extension TransferError {
    static func badText(_ what: String) -> Self { Self(.badArgument, "No \(what): it has characters that HTTP doesn't allow in a request's head").sent(false) }
}

private extension CustomHeader {
    func isNamed(_ name: [UInt8]) -> Bool {
        // (A copy of the reference: a span can't borrow a property.)
        let line = line
        return line.span.bytes.extracting(first: nameByteCount).equalsIgnoringASCIICase(name.span.bytes)
    }
}
