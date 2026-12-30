internal import ArgumentParser
internal import ArgumentParserMacros
internal import BytesCommandLine
internal import Darwin
internal import SwingCore

/// ping's options, as `Arguments` spells them.
///
/// (Names are written plainly, so that the parser makes only the definitions a command line names: swurl's `Swurl` says why.)
@DirectParsing
struct Options: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "swing", abstract: "Sends ICMP echo requests, as ping does.")

    // MARK: What's sent

    @Option(name: .customLong("count"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.count(text) })
    var count: Int?

    @Option(name: .customLong("size"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.size(text) })
    var size: Int?

    @Option(name: .customLong("sweep-largest"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.size(text) })
    var sweepLargest: Int?

    @Option(name: .customLong("sweep-smallest"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.size(text) })
    var sweepSmallest: Int?

    @Option(name: .customLong("sweep-step"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.increment(text) })
    var sweepStep: Int?

    @Option(name: .customLong("pattern"), parsing: .unconditional)
    var pattern: String?

    @Flag(name: .customLong("mask"))
    var mask = false

    @Flag(name: .customLong("timestamp"))
    var timestamp = false

    // MARK: When

    @Option(name: .customLong("interval"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.interval(text) })
    var interval: Int32?

    @Option(name: .customLong("wait"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.milliseconds(text, scale: 1) })
    var wait: Int32?

    @Option(name: .customLong("timeout"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.timeout(text) })
    var timeout: UInt32?

    @Option(name: .customLong("preload"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.preload(text) })
    var preload: Int?

    @Flag(name: .customLong("flood"))
    var flood = false

    @Flag(name: .customLong("once"))
    var once = false

    // MARK: How

    @Option(name: .customLong("interface"), parsing: .unconditional)
    var interface: String?

    @Option(name: .customLong("source"), parsing: .unconditional)
    var source: String?

    @Option(name: .customLong("multicast-interface"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.multicastInterface(text) })
    var multicastInterface: in_addr?

    /// IPv6's, by its number.
    @Option(name: .customLong("multicast-interface-name"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.multicastInterfaceIndex(text) })
    var multicastInterfaceIndex: UInt32?

    @Option(name: .customLong("multicast-ttl"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.hops(text, "multicast TTL") })
    var multicastTTL: Int32?

    @Option(name: .customLong("ttl"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.hops(text, "TTL") })
    var ttl: Int32?

    @Option(name: .customLong("tos"), parsing: .unconditional, transform: ValueFailures.recording { text throws(PingFailure) in try Values.typeOfService(text) })
    var typeOfService: UInt8?

    @Flag(name: .customLong("no-loop"))
    var noLoop = false

    @Flag(name: .customLong("no-cellular"))
    var noCellular = false

    @Flag(name: .customLong("dont-fragment"))
    var dontFragment = false

    @Flag(name: .customLong("dont-route"))
    var dontRoute = false

    @Flag(name: .customLong("debug"))
    var debug = false

    @Flag(name: .customLong("apple-connect"))
    var connect = false

    // MARK: What's told

    @Flag(name: .customLong("bell-losses"))
    var bellLosses = false

    @Flag(name: .customLong("bell-replies"))
    var bellReplies = false

    @Flag(name: .customLong("numeric"))
    var numeric = false

    @Flag(name: .customLong("hide-errors"))
    var hideErrors = false

    @Flag(name: .customLong("quiet"))
    var quiet = false

    @Flag(name: .customLong("verbose"))
    var verbose = false

    @Flag(name: .customLong("apple-time"))
    var showsTime = false

    @Flag(name: .customLong("apple-print-id"))
    var showsIdentifier = false

    @Flag(name: .customLong("apple-print-request"))
    var showsRequests = false

    /// - Throws: The first value that's wrong.
    static func parsed(_ arguments: [String]) throws(PingFailure) -> Self {
        try ValueFailures.first(as: PingFailure.self, in: { try parse(arguments) }) { PingFailure(message(for: $0)) }
    }

    /// What there is of them for a run. Which sizes make sense is seen later, where ping sees it.
    func settings(isRoot: Bool) -> PingSettings {
        var settings = PingSettings()
        settings.request = mask ? .mask : timestamp ? .timestamp : .echo
        settings.byteCount = size ?? settings.byteCount
        if let largest = sweepLargest, largest != 0 { settings.sweep = PingSettings.Sweep(smallest: sweepSmallest ?? 0, largest: largest, step: sweepStep ?? 1) }
        settings.count = count ?? 0
        settings.intervalMilliseconds = interval ?? settings.intervalMilliseconds
        settings.waitMilliseconds = wait ?? settings.waitMilliseconds
        settings.hidesLate = wait != nil
        settings.isFlood = flood
        settings.endsWithReply = once
        settings.isQuiet = quiet
        settings.hidesErrors = hideErrors
        settings.showsEverything = verbose && isRoot
        settings.ringsForReplies = bellReplies
        settings.ringsForLosses = bellLosses
        settings.showsTime = showsTime
        settings.showsIdentifier = showsIdentifier
        settings.showsRequests = showsRequests
        return settings
    }
}
