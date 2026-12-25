internal import Darwin

/// Why a test didn't go through: iperf3's error, by its number, which a server tells its client.
package struct TestFailure: Error, Equatable {
    package struct Code: RawRepresentable, Equatable, Sendable {
        package let rawValue: Int32
        package init(rawValue: Int32) { self.rawValue = rawValue }
        fileprivate init(_ rawValue: Int32) { self.rawValue = rawValue }
    }

    package let code: Code
    /// `errno`, where there was one.
    package let systemError: Int32
    /// `getaddrinfo`'s, where a name was the problem.
    package let lookupError: Int32
    /// The signal, for ``Code/interrupted``.
    package let signal: Int32

    package init(_ code: Code, systemError: Int32 = 0, lookupError: Int32 = 0, signal: Int32 = 0) {
        self.code = code
        self.systemError = systemError
        self.lookupError = lookupError
        self.signal = signal
    }

    /// `code`, for the system call that has just failed.
    static func system(_ code: Code) -> Self { Self(code, systemError: errno) }

    /// What iperf3 says about it.
    package var message: String {
        guard let (text, hasReason) = code.text else { return "int_errno=\(code.rawValue): \(systemError == 0 ? "" : Self.describe(systemError))" }
        guard hasReason else { return text }
        if systemError != 0 { return "\(text): \(Self.describe(systemError))" }
        return "\(text): \(lookupError == 0 ? "" : Self.describeLookup(lookupError))"
    }

    /// `strerror`.
    package static func describe(_ error: Int32) -> String {
        // Unsafe: C's text. Safe: it ends in a zero, and is copied before anything else can ask for one.
        unsafe strerror(error).map { unsafe String(cString: $0) } ?? ""
    }

    private static func describeLookup(_ error: Int32) -> String {
        // Unsafe: C's text. Safe: static, and ends in a zero.
        unsafe gai_strerror(error).map { unsafe String(cString: $0) } ?? ""
    }
}

package extension TestFailure.Code {
    static let none = Self(0), clientAndServer = Self(1), noRole = Self(2), serverOnly = Self(3), clientOnly = Self(4), duration = Self(5), streamCount = Self(6)
    static let blockSize = Self(7), bufferSize = Self(8), interval = Self(9), segmentSize = Self(10), noSendfile = Self(11), omission = Self(12), notImplemented = Self(13)
    static let file = Self(14), burst = Self(15), endConditions = Self(16), logFile = Self(17), noSCTP = Self(18), datagramSize = Self(20), trafficClass = Self(21)
    static let clientAuthentication = Self(22), serverAuthentication = Self(23), format = Self(24), reverseAndBidirectional = Self(25), port = Self(26), totalRate = Self(27)
    static let rateInterval = Self(28), skewThreshold = Self(29), idleTimeout = Self(30), receiveTimeout = Self(31), receiveTimeoutWithoutReceiving = Self(32)
    static let sendTimeout = Self(33), datagramsAndFile = Self(34), authorizedUsers = Self(35), keepalive = Self(36), durationExceedsServers = Self(37), unitValue = Self(38)
    static let noReceiveSkipping = Self(39), differentiatedServices = Self(40)
    static let newTest = Self(100), testInitialization = Self(101), listening = Self(102), connecting = Self(103), accepting = Self(104), sendingCookie = Self(105)
    static let receivingCookie = Self(106), controlWrite = Self(107), controlRead = Self(108), controlClosed = Self(109), unknownMessage = Self(110)
    static let sendingMessage = Self(111), receivingMessage = Self(112), sendingParameters = Self(113), receivingParameters = Self(114), sendingResults = Self(116)
    static let receivingResults = Self(117), waiting = Self(118), clientTerminated = Self(119), serverTerminated = Self(120), accessDenied = Self(121)
    static let setNoDelay = Self(122), setSegmentSize = Self(123), setBufferSize = Self(124), setTrafficClass = Self(125), setTrafficClassV6 = Self(126)
    static let reuseAddress = Self(128), affinity = Self(132), daemon = Self(133), processFile = Self(135), v6Only = Self(136), bufferSizeNotSet = Self(141)
    static let authorization = Self(142), bindingToDevice = Self(143), nothingReceived = Self(144), setDontFragment = Self(145), hostDevice = Self(147)
    static let threadCreation = Self(150), durationExpired = Self(160)
    static let creatingStream = Self(200), initializingStream = Self(201), streamListening = Self(202), streamConnecting = Self(203), streamAccepting = Self(204)
    static let streamWrite = Self(205), streamRead = Self(206), streamClosed = Self(207), streamID = Self(208)
    /// Ours: a signal came, which isn't an error to tell the other end.
    static let interrupted = Self(-1)

    /// The text, and whether the system's reason goes after it.
    private var _text: (StaticString, Bool)? {
        switch rawValue {
        case 0: ("no error", false)
        case 1: ("cannot be both server and client", false)
        case 2: ("must either be a client (-c) or server (-s)", false)
        case 3: ("some option you are trying to set is server only", false)
        case 4: ("some option you are trying to set is client only", false)
        case 5: ("test duration valid values are 0 to 86400 seconds", false)
        case 6: ("invalid number of parallel streams (min = 1, max = 128)", false)
        case 7: ("block size too large (maximum = 1048576 bytes)", false)
        case 8: ("socket buffer size too large (maximum = 536870912 bytes)", false)
        case 9: ("invalid report interval (min = 0.1, max = 60 seconds)", false)
        case 10: ("TCP MSS too large (maximum = 32767 bytes)", false)
        case 11: ("this OS does not support sendfile", false)
        case 12: ("bogus value for --omit (maximum = 600 seconds)", false)
        case 13: ("an option you are trying to set is not implemented yet", false)
        case 14: ("unable to open -F file", true)
        case 15: ("invalid burst count (maximum = 1000)", false)
        case 16: ("only one test end condition (-t, -n, -k) may be specified", false)
        case 17: ("unable to open log file", true)
        case 18: ("no SCTP support available", false)
        case 19: ("--bind must be specified to use --cport", false)
        case 20: ("block size invalid (minimum = 16 bytes, maximum = 65507 bytes)", false)
        case 21: ("bad TOS value (must be between 0 and 255 inclusive)", false)
        case 22: ("you must specify a username, password, and path to a valid RSA public key", false)
        case 23: ("you must specify a path to a valid RSA private key and a user credential file", false)
        case 24: ("bad format specifier (valid formats are in the set [kmgtKMGT])", false)
        case 25: ("cannot be both reverse and bidirectional", false)
        case 26: ("port number must be between 1 and 65535 inclusive", false)
        case 27: ("total required bandwidth is larger than server limit", false)
        case 28: ("invalid time interval for calculating average data rate", false)
        case 29: ("skew threshold must be a positive number", false)
        case 30: ("idle timeout parameter is not positive or larger than allowed limit", false)
        case 31: ("receive timeout value is incorrect or not in range", true)
        case 32: ("client receive timeout is valid only in receiving mode", true)
        case 33: ("send timeout value is incorrect or not in range", true)
        case 34: ("cannot transfer file using UDP", false)
        case 35: ("cannot access authorized users file", false)
        case 36: ("control connection Keepalive period should be larger than the full retry period (interval * count)", true)
        case 37: ("client's requested duration exceeds the server's maximum permitted limit", false)
        case 39: ("this OS does not support --skip-rx-copy", false)
        case 40:
            (
                "bad DSCP value (numeric: 0-63 inclusive, symbolic: one of [af11-13, af21-23, af31-33, af41-43, cs1-7, ef, va, lowdelay, throughput, reliability])",
                false
            )
        case 100: ("unable to create a new test", true)
        case 101: ("test initialization failed", true)
        case 102: ("unable to start listener for connections", true)
        case 103: ("unable to connect to server - server may have stopped running or use a different port, firewall issue, etc.", true)
        case 104: ("unable to accept connection from client", true)
        case 105: ("unable to send cookie to server", true)
        case 106: ("unable to receive cookie at server", true)
        case 107: ("unable to write to the control socket", true)
        case 108: ("unable to read from the control socket", true)
        case 109: ("control socket has closed unexpectedly", false)
        case 110: ("received an unknown control message (ensure other side is iperf3 and not iperf)", false)
        case 111: ("unable to send control message - port may not be available, the other side may have stopped running, etc.", true)
        case 112: ("unable to receive control message - port may not be available, the other side may have stopped running, etc.", true)
        case 113: ("unable to send parameters to server", true)
        case 114: ("unable to receive parameters from client", true)
        case 115: ("unable to package results", true)
        case 116: ("unable to send results", true)
        case 117: ("unable to receive results", true)
        case 118: ("select failed", true)
        case 119: ("the client has terminated", false)
        case 120: ("the server has terminated", false)
        case 121: ("the server is busy running a test. try again later", false)
        case 122: ("unable to set TCP/SCTP NODELAY", true)
        case 123: ("unable to set TCP/SCTP MSS", true)
        case 124: ("unable to set socket buffer size", true)
        case 125: ("unable to set IP TOS", true)
        case 126: ("unable to set IPv6 traffic class", true)
        case 127: ("unable to set IPv6 flow label", false)
        case 128: ("unable to reuse address on socket", true)
        case 129: ("unable to set socket to non-blocking", true)
        case 130: ("unable to set socket window size", true)
        case 131: ("protocol does not exist", false)
        case 132: ("unable to set CPU affinity", true)
        case 133: ("unable to become a daemon", true)
        case 134: ("unable to set TCP_CONGESTION: Supplied congestion control algorithm not supported on this host", false)
        case 135: ("unable to write PID file", true)
        case 136: ("Unable to set/reset IPV6_V6ONLY", true)
        case 140: ("unable to set socket pacing", true)
        case 141: ("socket buffer size not set correctly", false)
        case 142: ("test authorization failed", false)
        case 143: ("Unable to bind-to-device (check perror, maybe permissions?)", false)
        case 144: ("idle timeout for receiving data", false)
        case 145: ("unable to set IP Do-Not-Fragment flag", false)
        case 146: ("`<ip>%<dev>` is not supported as system does not support bind to device", false)
        case 147: ("host device name (ip%<dev>) is supported (and required) only for IPv6 link-local address", false)
        case 148: ("unable to set TCP USER_TIMEOUT", true)
        case 150: ("unable to create thread", true)
        case 151: ("unable to cancel thread", true)
        case 152: ("unable to join thread", true)
        case 153: ("unable to create thread attributes", true)
        case 154: ("unable to destroy thread attributes", false)
        case 155: ("unable to set socket keepalive (SO_KEEPALIVE) option", true)
        case 156: ("unable to set socket keepalive TCP period (TCP_KEEPIDLE) option", true)
        case 157: ("unable to set/get socket keepalive TCP retry interval (TCP_KEEPINTVL) option", true)
        case 158: ("unable to set/get socket keepalive TCP number of retries (TCP_KEEPCNT) option", true)
        case 159: ("unable to change mask of blocked signals", false)
        case 160: ("server test duration expired", true)
        case 200: ("unable to create a new stream", true)
        case 201: ("unable to initialize stream", true)
        case 202: ("unable to start stream listener", true)
        case 203: ("unable to connect stream", true)
        case 204: ("unable to accept stream connection", true)
        case 205: ("unable to write to stream socket", true)
        case 206: ("unable to read from stream socket", true)
        case 207: ("stream socket has closed unexpectedly", false)
        case 208: ("stream has an invalid id", false)
        case 300: ("unable to create new timer", true)
        case 301: ("unable to update timer", true)
        default: nil
        }
    }

    fileprivate var text: (String, Bool)? { _text.map { ("\($0.0)", $0.1) } }
}
