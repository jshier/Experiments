internal import Bytes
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
        let isBlank = line[(separator + 1)...].allSatisfy { $0 == 0x20 || $0 == 0x09 }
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

    /// Its size, or `nil` when unknown.
    public var byteCount: Int? {
        switch self {
        case .none: 0
        case let .bytes(bytes): bytes.count
        case let .file(_, _, count): count
        case .stream: nil
        case let .multipart(form): form.byteCount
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
    /// The value after `Authorization: `, made from `-u` or `--oauth2-bearer`; empty for none.
    public var authorization: [UInt8] = []
    /// `-r`: the value after `bytes=`; empty for none.
    public var range: [UInt8] = []
    /// `-C`: where the download goes on from, or 0.
    public var resumeOffset = 0
    /// `--compressed`.
    public var acceptsCompression = false
    /// `-z`: the whole field (`If-Modified-Since: …`), without its CR LF; empty for none.
    public var condition: [UInt8] = []
    /// `--request-target`: sent instead of the URL's path and query.
    public var target: [UInt8]?
    /// `--expect100-timeout`, in nanoseconds.
    public var expectTimeout: UInt64 = 1_000_000_000

    public init() {}

    /// The header the user gave for `name` (the first, as curl), which replaces swurl's own.
    func header(_ name: StaticString) -> CustomHeader? {
        headers.first { header in
            header.nameByteCount == name.utf8CodeUnitCount && !header.hasBlankBeforeColon
                && HTTPToken.equalsIgnoringCase(header.line.span.bytes.extracting(0..<header.nameByteCount), name.bytes)
        }
    }
}

/// `-L` and its companions.
public struct RedirectOptions: Sendable {
    public var follows = false
    /// `--max-redirs`, or -1 for no limit.
    public var maximumCount = 50
    /// `--post301`, `--post302`, `--post303`: a POST stays one.
    public var keepsPost301 = false, keepsPost302 = false, keepsPost303 = false
    /// `--location-trusted`: credentials go wherever a redirect points.
    public var trustsEveryHost = false

    public init() {}
}
