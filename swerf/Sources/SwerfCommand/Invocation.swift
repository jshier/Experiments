internal import ArgumentParser
internal import BytesCommandLine
internal import Darwin
internal import FileBytes
package import SwerfCore

/// How results are told.
package struct ReportOptions: Sendable {
    package enum JSONOutput: Sendable { case whole, stream, streamAndWhole }

    /// `-f`'s letter: capitals for bytes, others for bits; `a` for whichever fits.
    package var unit: Character = "a"
    package var json: JSONOutput?
    package var isVerbose = false
    /// `strftime`'s, for what goes before every line.
    package var timestampFormat: String?
    /// 0 for none.
    package var debugLevel = 0

    package init() {}
}

/// What a command line asks for.
package struct Invocation {
    package enum Role {
        case server(ServerOptions, ServerAuthorization?)
        case client(ClientOptions, TestSettings, ClientCredentials?)
    }

    package var role: Role
    package var report = ReportOptions()
    package var warnings: [String] = []
    package var logFile: String?, processFile: String?
    package var isDaemon = false, isOneOff = false

    /// Reads options.
    ///
    /// - Parameter readPassword: Asks for it, if it's needed; `nil` when there's nobody to ask.
    /// - Throws: The first thing that's wrong with them.
    package init(_ arguments: [String], readPassword: () -> String?) throws(ParameterFailure) {
        try self.init(Self.parse(arguments), readPassword)
    }

    /// Only checks options up to where something else ends them.
    package static func check(_ arguments: [String]) throws(ParameterFailure) { _ = try parse(arguments) }

    private static func parse(_ arguments: [String]) throws(ParameterFailure) -> Options {
        try ValueFailures.first(as: ParameterFailure.self, in: { try Options.parse(arguments) }) { ParameterFailure(Options.message(for: $0)) }
    }

    private init(_ options: Options, _ readPassword: () -> String?) throws(ParameterFailure) {
        // iperf3's checks, in its order.
        let isClient = options.client != nil, isServer = options.server
        if isClient, options.isForServer { throw ParameterFailure(.serverOnly) }
        if isServer, options.isForClient { throw ParameterFailure(.clientOnly) }
        if options.segmentationOffload { warnings.append("--gsro requested but UDP GSO/GRO not supported on this client; will only be enabled on server if supported") }

        var credentials: ClientCredentials?, authorization: ServerAuthorization?
        if isClient {
            credentials = try Self.credentials(options, readPassword)
            if options.privateKeyPath != nil || options.authorizedUsersPath != nil || options.timeSkewThreshold != nil { throw ParameterFailure(.serverOnly) }
            let receivesOnly = options.reverse
            if options.receiveTimeout != nil, !receivesOnly, !options.bidirectional { throw ParameterFailure(.receiveTimeoutWithoutReceiving) }
        } else if isServer {
            authorization = try Self.authorization(options)
        }
        if options.file != nil, options.udp { throw ParameterFailure(.datagramsAndFile) }

        let settings = try Self.settings(options, isClient: isClient)
        var local = LocalOptions()
        if let interval = options.interval { local.interval = interval }
        if let timeout = options.receiveTimeout { local.receiveTimeout = UInt64(timeout) * 1_000_000 }
        local.file = options.file
        if let count = options.threads { local.threadCount = count }
        if let count = options.batch { local.maximumBatch = count }
        var end = LocalEnd()
        end.host = options.bind
        end.device = options.bindDevice
        end.family = switch options.family { case "4": AF_INET case "6": AF_INET6 default: AF_UNSPEC }

        if let host = options.client {
            var client = ClientOptions()
            client.host = host
            client.port = options.port ?? client.port
            client.end = end
            client.end.port = options.clientPort ?? 0
            client.connectTimeout = options.connectTimeout.flatMap { $0 > 0 ? UInt64(min($0, 1 << 40)) * 1_000_000 : nil }
            client.local = local
            role = .client(client, settings, credentials)
        } else if isServer {
            var server = ServerOptions()
            server.port = options.port ?? server.port
            server.end = end
            server.idleTimeout = options.idleTimeout ?? 0
            server.maximumDuration = options.serverMaxDuration ?? 0
            server.maximumRate = options.serverBitrateLimit?.bitsPerSecond ?? 0
            server.rateInterval = options.serverBitrateLimit?.interval ?? server.rateInterval
            server.local = local
            role = .server(server, authorization)
        } else {
            throw ParameterFailure(.noRole)
        }
        if options.json || options.jsonStream { report.json = !options.jsonStream ? .whole : options.jsonStreamFullOutput ? .streamAndWhole : .stream }
        report.unit = options.format ?? "a"
        report.isVerbose = options.verbose
        report.timestampFormat = options.timestamps
        if let level = options.debug { report.debugLevel = Values.integer(level) < 0 ? 4 : max(Values.integer(level), 1) }
        logFile = options.logFile
        processFile = options.processFile
        isDaemon = options.daemon
        isOneOff = options.oneOff
        if report.json != nil {
            if options.format != nil { warnings.append("Report format (-f) flag ignored with JSON output (-J)") }
            if options.verbose { warnings.append("Verbose output (-v) may interfere with JSON output (-J)") }
            if options.debug != nil { warnings.append("Debug output (-d) may interfere with JSON output (-J)") }
        }
    }

    private static func settings(_ options: Options, isClient: Bool) throws(ParameterFailure) -> TestSettings {
        var settings = TestSettings()
        settings.isDatagrams = options.udp
        let length = options.length ?? 0
        if options.udp {
            guard length == 0 || TestSettings.Limits.datagramByteCounts ~= length else { throw ParameterFailure(length > TestSettings.Limits.blockByteCount ? .blockSize : .datagramSize) }
            settings.blockByteCount = length
        } else {
            guard length <= TestSettings.Limits.blockByteCount else { throw ParameterFailure(.blockSize) }
            settings.blockByteCount = length == 0 ? TestSettings.defaultBlockByteCount : length
        }
        settings.rate = options.bitrate?.bitsPerSecond ?? (options.udp ? 1 << 20 : 0)
        settings.burst = options.bitrate?.burst ?? 0
        settings.byteCount = options.bytes ?? 0
        settings.blockCount = options.blockCount ?? 0
        if settings.byteCount == 0, settings.blockCount == 0, options.time == nil, isClient, let path = options.file {
            settings.byteCount = FileIO.identity([UInt8](path.utf8)).map { Int(clamping: $0.byteCount) } ?? 0
        }
        if settings.byteCount != 0 || settings.blockCount != 0 {
            guard options.time == nil, settings.byteCount == 0 || settings.blockCount == 0 else { throw ParameterFailure(.endConditions) }
            settings.duration = 0
        } else {
            settings.duration = options.time ?? settings.duration
        }
        settings.omission = options.omit ?? 0
        settings.segmentByteCount = options.segmentSize ?? 0
        settings.hasNoDelay = options.noDelay
        settings.streamCount = options.parallel ?? 1
        settings.direction = options.bidirectional ? .bidirectional : options.reverse ? .reverse : .forward
        settings.windowByteCount = options.window ?? 0
        settings.pacingRate = options.pacingRate ?? 0
        settings.pacingTimer = options.pacingTimer.map { min($0, Int(Int32.max)) } ?? settings.pacingTimer
        settings.usesSegmentationOffload = options.segmentationOffload
        settings.trafficClass = options.trafficClass ?? 0
        settings.title = options.title
        settings.extraData = options.extraData
        settings.getsServerOutput = options.getServerOutput
        settings.uses64BitCounters = options.datagramCounters64Bit
        settings.repeatsPayload = options.repeatingPayload
        settings.isZeroCopy = options.zeroCopy
        settings.doesNotFragment = options.dontFragment
        settings.skipsReceiveCopy = options.skipReceiveCopy
        return settings
    }

    private static func credentials(_ options: Options, _ readPassword: () -> String?) throws(ParameterFailure) -> ClientCredentials? {
        guard options.userName != nil || options.publicKeyPath != nil else { return nil }
        guard let user = options.userName, let path = options.publicKeyPath, let key = ClientCredentials.key(at: path), let password = readPassword() else {
            throw ParameterFailure(.clientAuthentication)
        }
        return ClientCredentials(userName: user, password: password, key: key, usesPKCS1Padding: options.usePKCS1Padding)
    }

    private static func authorization(_ options: Options) throws(ParameterFailure) -> ServerAuthorization? {
        guard options.privateKeyPath != nil || options.authorizedUsersPath != nil else { return nil }
        guard let keyPath = options.privateKeyPath, let usersPath = options.authorizedUsersPath else { throw ParameterFailure(.serverAuthentication) }
        guard unsafe access(usersPath, R_OK) == 0 else { throw ParameterFailure(.authorizedUsers) }
        guard let key = ServerAuthorization.key(at: keyPath) else { throw ParameterFailure(.serverAuthentication) }
        return ServerAuthorization(key: key, usersPath: usersPath, skewThreshold: options.timeSkewThreshold ?? 10, usesPKCS1Padding: options.usePKCS1Padding)
    }
}

private extension Options {
    /// Whether an option is there that only a server has.
    var isForServer: Bool {
        daemon || oneOff || serverBitrateLimit != nil || idleTimeout != nil || serverMaxDuration != nil || privateKeyPath != nil || timeSkewThreshold != nil || usePKCS1Padding
    }

    /// Whether an option is there that only a client has.
    var isForClient: Bool {
        udp || bitrate != nil || time != nil || bytes != nil || blockCount != nil || length != nil || parallel != nil || reverse || bidirectional || window != nil || segmentSize != nil
            || noDelay || trafficClass != nil || extraData != nil || zeroCopy || repeatingPayload || omit != nil || title != nil || getServerOutput || datagramCounters64Bit
            || noSocketPacing || pacingRate != nil || dontFragment || userName != nil || publicKeyPath != nil || skipReceiveCopy || pacingTimer != nil || connectTimeout != nil
            || segmentationOffload
    }
}
