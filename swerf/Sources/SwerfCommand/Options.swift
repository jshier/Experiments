internal import ArgumentParser
internal import ArgumentParserMacros
internal import SwerfCore

/// iperf3's options, as `Arguments` spells them.
///
/// (Names are written plainly, so that the parser makes only the definitions a command line names: swurl's `Swurl` says why. The help is iperf3's:
/// `Help`.)
@DirectParsing
struct Options: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "swerf", abstract: "Measures how fast a network is, with iperf3's protocol.")

    // MARK: Either end

    @Option(name: .customLong("port"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try port(text) })
    var port: Int?

    @Option(name: .customLong("format"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try format(text) })
    var format: Character?

    @Option(name: .customLong("interval"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try interval(text, .interval) })
    var interval: Double?

    @Option(name: .customLong("pidfile"), parsing: .unconditional)
    var processFile: String?

    @Option(name: .customLong("file"), parsing: .unconditional)
    var file: String?

    @Option(name: .customLong("bind"), parsing: .unconditional)
    var bind: String?

    @Option(name: .customLong("bind-dev"), parsing: .unconditional)
    var bindDevice: String?

    @Flag(name: .customLong("verbose"))
    var verbose = false

    @Flag(name: .customLong("json"))
    var json = false

    @Flag(name: .customLong("json-stream"))
    var jsonStream = false

    @Flag(name: .customLong("json-stream-full-output"))
    var jsonStreamFullOutput = false

    @Option(name: .customLong("logfile"), parsing: .unconditional)
    var logFile: String?

    @Flag(name: .customLong("forceflush"))
    var forceFlush = false

    @Option(name: .customLong("timestamps"), parsing: .unconditional)
    var timestamps: String?

    @Option(name: .customLong("rcv-timeout"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 100...86_400_000, .receiveTimeout)
    })
    var receiveTimeout: Int?

    @Option(name: .customLong("debug"), parsing: .unconditional)
    var debug: String?

    /// `-4` or `-6`, whichever comes last.
    @Option(name: .customLong("family"), parsing: .unconditional)
    var family: String?

    // MARK: The server

    @Flag(name: .customLong("server"))
    var server = false

    @Flag(name: .customLong("daemon"))
    var daemon = false

    @Flag(name: .customLong("one-off"))
    var oneOff = false

    @Option(name: .customLong("server-bitrate-limit"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try rateLimit(text) })
    var serverBitrateLimit: RateLimit?

    @Option(name: .customLong("idle-timeout"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 1...86400, .idleTimeout)
    })
    var idleTimeout: Int?

    @Option(name: .customLong("server-max-duration"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 0...86400, .duration)
    })
    var serverMaxDuration: Int?

    @Option(name: .customLong("rsa-private-key-path"), parsing: .unconditional)
    var privateKeyPath: String?

    @Option(name: .customLong("authorized-users-path"), parsing: .unconditional)
    var authorizedUsersPath: String?

    @Option(name: .customLong("time-skew-threshold"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 1...Int(Int32.max), .skewThreshold)
    })
    var timeSkewThreshold: Int?

    @Flag(name: .customLong("use-pkcs1-padding"))
    var usePKCS1Padding = false

    // MARK: The client

    @Option(name: .customLong("client"), parsing: .unconditional)
    var client: String?

    @Flag(name: .customLong("udp"))
    var udp = false

    @Option(name: .customLong("connect-timeout"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try Values.count(text) })
    var connectTimeout: Int?

    @Option(name: .customLong("bitrate"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try rate(text) })
    var bitrate: Rate?

    @Option(name: .customLong("pacing-timer"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try Values.count(text) })
    var pacingTimer: Int?

    @Option(name: .customLong("fq-rate"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try Values.rate(text) })
    var pacingRate: UInt64?

    @Flag(name: .customLong("no-fq-socket-pacing"))
    var noSocketPacing = false

    @Option(name: .customLong("time"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 0...TestSettings.Limits.duration, .duration)
    })
    var time: Int?

    @Option(name: .customLong("bytes"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try Values.count(text) })
    var bytes: Int?

    @Option(name: .customLong("blockcount"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try Values.count(text) })
    var blockCount: Int?

    @Option(name: .customLong("length"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try Values.count(text) })
    var length: Int?

    @Option(name: .customLong("cport"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try port(text) })
    var clientPort: Int?

    @Option(name: .customLong("parallel"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 1...TestSettings.Limits.streamCount, .streamCount)
    })
    var parallel: Int?

    @Flag(name: .customLong("reverse"))
    var reverse = false

    @Flag(name: .customLong("bidir"))
    var bidirectional = false

    @Option(name: .customLong("window"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try window(text) })
    var window: Int?

    @Option(name: .customLong("set-mss"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 0...TestSettings.Limits.segmentByteCount, .segmentSize)
    })
    var segmentSize: Int?

    @Flag(name: .customLong("no-delay"))
    var noDelay = false

    /// `-S` or `--dscp`, whichever comes last.
    @Option(name: .customLong("tos"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in try Values.trafficClass(text) })
    var trafficClass: Int?

    @Flag(name: .customLong("zerocopy"))
    var zeroCopy = false

    @Flag(name: .customLong("skip-rx-copy"))
    var skipReceiveCopy = false

    @Option(name: .customLong("omit"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        try whole(text, 0...TestSettings.Limits.omission, .omission)
    })
    var omit: Int?

    @Option(name: .customLong("title"), parsing: .unconditional)
    var title: String?

    @Option(name: .customLong("extra-data"), parsing: .unconditional)
    var extraData: String?

    @Flag(name: .customLong("get-server-output"))
    var getServerOutput = false

    @Flag(name: .customLong("udp-counters-64bit"))
    var datagramCounters64Bit = false

    @Flag(name: .customLong("gsro"))
    var segmentationOffload = false

    @Flag(name: .customLong("repeating-payload"))
    var repeatingPayload = false

    @Flag(name: .customLong("dont-fragment"))
    var dontFragment = false

    @Option(name: .customLong("username"), parsing: .unconditional)
    var userName: String?

    @Option(name: .customLong("rsa-public-key-path"), parsing: .unconditional)
    var publicKeyPath: String?

    // MARK: swerf's own

    @Option(name: .customLong("threads"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        let count = Values.integer(text)
        guard 1...128 ~= count else { throw ParameterFailure("invalid number of threads (min = 1, max = 128)") }
        return count
    })
    var threads: Int?

    @Option(name: .customLong("batch"), parsing: .unconditional, transform: ParameterFailure.recording { text throws(ParameterFailure) in
        let count = Values.integer(text)
        guard 1...64 ~= count else { throw ParameterFailure("invalid number of datagrams in a call (min = 1, max = 64)") }
        return count
    })
    var batch: Int?
}

/// `-b RATE/BURST`.
struct Rate: Sendable, Equatable {
    var bitsPerSecond: UInt64
    var burst: Int?
}

/// `--server-bitrate-limit RATE/SECONDS`.
struct RateLimit: Sendable, Equatable {
    var bitsPerSecond: UInt64
    var interval: Double?
}

private extension Options {
    static func whole(_ text: String, _ range: ClosedRange<Int>, _ code: TestFailure.Code) throws(ParameterFailure) -> Int {
        let value = Values.integer(text)
        guard range.contains(value) else { throw ParameterFailure(code) }
        return value
    }

    static func port(_ text: String) throws(ParameterFailure) -> Int { try whole(text, 1...65535, .port) }

    static func format(_ text: String) throws(ParameterFailure) -> Character {
        guard let letter = text.first, "kKmMgGtT".contains(letter) else { throw ParameterFailure(.format) }
        return letter
    }

    /// 0, or 0.1 to 60 seconds.
    static func interval(_ text: String, _ code: TestFailure.Code) throws(ParameterFailure) -> Double {
        let value = Values.decimal(text)
        guard value == 0 || 0.1...60 ~= value else { throw ParameterFailure(code) }
        return value
    }

    static func rate(_ text: String) throws(ParameterFailure) -> Rate {
        let (rate, number) = Values.divided(text), burst = number.map(Values.integer)
        if let burst, !(1...TestSettings.Limits.burst ~= burst) { throw ParameterFailure(.burst) }
        return try Rate(bitsPerSecond: Values.rate(rate), burst: burst)
    }

    static func rateLimit(_ text: String) throws(ParameterFailure) -> RateLimit {
        let (rate, number) = Values.divided(text)
        var interval: Double?
        if let number { interval = try self.interval(number, .rateInterval) }
        return try RateLimit(bitsPerSecond: Values.rate(rate), interval: interval)
    }

    static func window(_ text: String) throws(ParameterFailure) -> Int {
        let value = try Values.scaled(text, kilo: 1024)
        guard value >= 0, value <= Double(TestSettings.Limits.bufferByteCount) else { throw ParameterFailure(.bufferSize) }
        return Int(value)
    }
}
