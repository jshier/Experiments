internal import Bytes
internal import Darwin
internal import HTTP2
internal import HTTP3
package import HTTPBytes

/// Why a transfer failed: curl's exit code and the sentence shown after it.
public struct TransferError: Error, Sendable {
    // (The two small ones share a word: four words are thrown in registers, and with a fifth every function on the way moved it through memory. 32 bytes.)
    public var code: TransferErrorCode
    /// The system call's error behind it, or 0 (`ECONNREFUSED` decides `--retry-connrefused`).
    public var systemError: Int32
    /// What `swurl: (N) …` says.
    public var message: String
    /// Why the source of the request's body gave it up, in its own words (``BodySourceFailure``).
    public var underlying: any Error?

    public init(_ code: TransferErrorCode, _ message: String, systemError: Int32 = 0) {
        self.code = code
        self.message = message
        self.systemError = systemError
    }
}

// What's said in more than one place. (Most words are curl's, which people and programs look for: they change only when curl's do.)
package extension TransferError {
    // MARK: Before a request

    /// A URL that isn't one, for the reason its reader gives, or `nil` for one that's only of no use here.
    static func rejectedURL(_ reason: HTTPURLError? = nil) -> Self { Self(.malformedURL, reason.map { "URL rejected: \($0.curlDescription)" } ?? "URL rejected") }

    /// What's to be sent can't be read.
    static func unreadable(_ systemError: Int32 = 0) -> Self { Self(.readError, "Failed to open/read local data from file/application", systemError: systemError) }

    static func connectionTimedOut(since start: UInt64, at time: UInt64) -> Self { Self(.timedOut, "Connection timed out after \((time &- start) / 1_000_000) milliseconds") }

    /// The system has no thread left for a socket's.
    static var noThread: Self { Self(.failedInitialization, "No thread", systemError: EAGAIN) }
    static func unwatchable(_ systemError: Int32) -> Self { Self(.failedInitialization, "Can't wait for a socket: \(String(systemError: systemError))", systemError: systemError) }

    // MARK: A connection

    /// Another thread ended it while it was made, or its task was cancelled.
    static var cancelled: Self { Self(.cancelled, "Cancelled") }
    /// A proxy's tunnel that can't be asked for, or that isn't there in time.
    static var unsentTunnel: Self { Self(.sendError, "Failed sending CONNECT to proxy") }
    static var lateTunnel: Self { Self(.timedOut, "Proxy CONNECT aborted due to timeout") }
    static var brokenHTTP2: Self { Self(.http2, "Error in the HTTP2 framing layer") }
    internal static func brokenHTTP2(_ code: HTTP2ErrorCode) -> Self { Self(.http2, "Error in the HTTP2 framing layer: \(code)") }
    /// The server did nothing with the request.
    internal static func refused(_ stream: HTTP2StreamID) -> Self { Self(.http2Stream, "HTTP/2 stream \(stream.rawValue) was not closed cleanly: REFUSED_STREAM (err 7)") }
    static var closedQUIC: Self { Self(.quicConnect, "QUIC connection closed") }
    static var closingHTTP3: Self { Self(.http3, "The HTTP/3 connection is closing") }
    static var closedHTTP3: Self { Self(.http3, "HTTP/3 connection closed") }
    internal static func brokenHTTP3(_ code: HTTP3ErrorCode) -> Self { Self(.http3, "HTTP/3 connection error: \(code)") }

    // MARK: A response

    static var emptyReply: Self { Self(.gotNothing, "Empty reply from server") }
    static var invalidStatusLine: Self { Self(.weirdServerReply, "Invalid status line") }
    /// HTTP/2 where HTTP/1 was asked for.
    static var mismatchedVersion: Self { Self(.weirdServerReply, "Version mismatch (from HTTP/1 to HTTP/2)") }
    static var unsupportedVersion: Self { Self(.unsupportedProtocol, "Unsupported HTTP version in response") }
    static var headless: Self { Self(.unsupportedProtocol, "Received HTTP/0.9 when not allowed") }
    /// A field, or part of a form.
    static var valueTooLarge: Self { Self(.tooLarge, "A value or data field grew larger than allowed") }
    static var headTooLarge: Self { Self(.receiveError, "Too large response headers: more than \(ResponseReader.maximumHeadByteCount)") }
    static func httpError(_ status: Int) -> Self { Self(.httpError, "The requested URL returned error: \(status)") }

    // MARK: Its body

    static var unfinishedBody: Self { Self(.partialFile, "transfer closed with outstanding read data remaining") }
    /// The size that's announced is over the limit.
    static var tooLarge: Self { Self(.fileSizeExceeded, "Maximum file size exceeded") }
    static func tooLarge(_ limit: Int, after byteCount: Int) -> Self { Self(.fileSizeExceeded, "Exceeded the maximum allowed file size (\(limit)) with \(byteCount) bytes") }
    /// Its bytes can't be written.
    static func unwritable(_ systemError: Int32 = 0) -> Self { Self(.writeError, "Failed writing received data to disk/application", systemError: systemError) }
    static func unwritable(ofByteCount byteCount: Int) -> Self { Self(.writeError, "client returned ERROR on write of \(byteCount) bytes") }
}

/// curl's exit codes (`man curl`, "EXIT CODES"), those swurl can end with.
public enum TransferErrorCode: Int32, Sendable {
    /// The task that asked was cancelled. (Not one of curl's: a command has none.)
    case cancelled = -1
    case unsupportedProtocol = 1
    case failedInitialization = 2
    case malformedURL = 3
    case notBuiltIn = 4
    case couldNotResolveProxy = 5
    case couldNotResolveHost = 6
    case couldNotConnect = 7
    case weirdServerReply = 8
    case http2 = 16
    case partialFile = 18
    case httpError = 22
    case writeError = 23
    case uploadFailed = 25
    case readError = 26
    case outOfMemory = 27
    case timedOut = 28
    case rangeError = 33
    case tlsConnectError = 35
    case badDownloadResume = 36
    case abortedByCallback = 42
    case badArgument = 43
    case interfaceFailed = 45
    case tooManyRedirects = 47
    case optionSyntax = 49
    case gotNothing = 52
    case sendError = 55
    case receiveError = 56
    case certificateProblem = 58
    case badCipher = 59
    case peerVerificationFailed = 60
    case badContentEncoding = 61
    case fileSizeExceeded = 63
    case rewindFailed = 65
    case caCertificateFile = 77
    case loginDenied = 67
    case revocationListFile = 82
    case pinnedKeyMismatch = 90
    case badCertificateStatus = 91
    case http2Stream = 92
    case http3 = 95
    case quicConnect = 96
    case proxy = 97
    case tooLarge = 100
}
