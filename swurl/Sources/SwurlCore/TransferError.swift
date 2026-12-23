/// Why a transfer failed: curl's exit code and the sentence shown after it.
public struct TransferError: Error, Sendable {
    public var code: TransferErrorCode
    /// What `swurl: (N) …` says.
    public var message: String
    /// The system call's error behind it, or 0 (`ECONNREFUSED` decides `--retry-connrefused`).
    public var systemError: Int32

    public init(_ code: TransferErrorCode, _ message: String, systemError: Int32 = 0) {
        self.code = code
        self.message = message
        self.systemError = systemError
    }
}

/// curl's exit codes (`man curl`, "EXIT CODES"), those swurl can end with.
public enum TransferErrorCode: Int32, Sendable {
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
    case badArgument = 43
    case interfaceFailed = 45
    case tooManyRedirects = 47
    case optionSyntax = 49
    case gotNothing = 52
    case sendError = 55
    case receiveError = 56
    case peerVerificationFailed = 60
    case badContentEncoding = 61
    case fileSizeExceeded = 63
    case rewindFailed = 65
    case caCertificateFile = 77
    case http2Stream = 92
    case http3 = 95
    case quicConnect = 96
    case tooLarge = 100
}
