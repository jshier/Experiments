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
public enum RequestKind: Sendable, Equatable { case get, head, post, put }

/// Everything about the request but where it goes: what stays the same across redirects, unless a redirect's rules say
/// otherwise.
public struct RequestOptions: Sendable {
    public var kind = RequestKind.get
    /// `-X`: sent instead of the kind's method, on every redirect too.
    public var customMethod: [UInt8]?
    public var version = HTTPVersion.http1_1
    public var headers: [CustomHeader] = []
    public var body = RequestBody.none
    /// The body's `Content-Type` when no `-H` gives one; empty sends none.
    public var contentType: StaticString = "application/x-www-form-urlencoded"
    public var userAgent: [UInt8] = []
    public var referer: [UInt8] = []
    /// `;auto` in `-e`: a redirect's referer is the URL it came from.
    public var refersAutomatically = false
    /// `-b NAME=VALUE`, sent as given.
    public var cookies: [UInt8] = []
    /// `-u`.
    public var credentials: Credentials?
    /// `--oauth2-bearer`'s token.
    public var bearer: SecretBytes?
    /// The ways of saying who's asking that may be used: one alone at once, more once the server has said which it takes.
    public var schemes = AuthenticationSchemes.basic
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
    /// The body that goes with the head just written: none with a request that only asks what the server wants to know.
    func sentBody(_ framing: RequestFraming) -> RequestBody {
        guard authentication?.isProbe ?? false else { return body }
        return framing.isChunked ? .bytes([]) : .none
    }
}
