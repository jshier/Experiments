internal import Bytes

/// A run of ping: what to send and when, what an answer means, and all the text there is about it.
///
/// It does nothing itself. Whoever runs it sends ``packet``, waits until ``due``, hands over what comes, and writes ``output``: so a test can give it any
/// times, any packets, and root's options.
public struct PingSession {
    /// What to do now that the time has come.
    package enum Turn {
        case send
        /// Everything was sent: answers may still come.
        case wait
        case end
    }

    /// A packet that has left.
    private struct Departure {
        /// Its number, counted from 0 without an end; -1 for none.
        var number = -1
        var time: UInt64 = 0
        /// The first eight bytes of its data.
        var stamp: UInt64 = 0
        var isAnswered = false
    }

    /// As many as ping knows duplicates of.
    private static let departureCount = 1024

    public private(set) var packet: EchoPacket
    /// What's to be written, and was not yet.
    public var output: [UInt8] = []

    private let settings: PingSettings
    var isFlooding: Bool { settings.isFlood }
    private let host: [UInt8]
    private let destination: Endpoint
    /// Its family is the run's: an IPv6 run sends ICMPv6 echo requests, and is told of messages without their IP header.
    private let isIPv4: Bool
    private let replyType: UInt8
    private let identifier: UInt16
    /// The identifier as it's in a packet, its first byte the lower: ping stores it in this machine's order, ping6 in the network's.
    private let sentIdentifier: UInt16
    private let hidesDuplicates: Bool
    /// Seconds east of Greenwich.
    private let zoneOffset: Int

    private var departures = [Departure](repeating: Departure(), count: departureCount)
    /// The data's bytes now.
    private var byteCount: Int
    private var transmitted = 0, received = 0, repeated = 0, late = 0, mostMissing = 0
    private var transmittedOfSize = 0
    /// Whether answers are timed: the last packet had room for a time, and no answer since was too short for one.
    private var isTiming = false
    private var stamp: UInt64 = 0
    private var times = RoundTrips()
    /// The longest round trip that was measured here, in nanoseconds: what a packet says about itself doesn't decide how long to wait.
    private var longest: UInt64 = 0
    private var last: UInt64 = 0, interval: UInt64
    private var isAlmostDone = false
    /// The route shown last, so that the same isn't shown again.
    var lastRoute: [UInt8] = []

    /// - Parameters:
    ///   - host: The destination as it's shown.
    ///   - hidesDuplicates: Whether many may answer: a group's address, or a network's.
    /// - Precondition: An IPv6 destination is asked for an echo: there's no other request.
    public init(_ settings: PingSettings, host: [UInt8], destination: Endpoint, identifier: UInt16, hidesDuplicates: Bool = false, zoneOffset: Int = 0) {
        isIPv4 = destination.address.isIPv4
        precondition(isIPv4 || settings.request == .echo, "Not a request of ICMPv6")
        self.settings = settings
        self.host = host
        self.destination = destination
        self.identifier = identifier
        sentIdentifier = isIPv4 ? identifier : identifier.byteSwapped
        replyType = isIPv4 ? settings.request.reply : ControlMessage6.reply
        self.hidesDuplicates = hidesDuplicates
        self.zoneOffset = zoneOffset
        byteCount = settings.sweep?.smallest ?? settings.byteCount
        let capacity = max(settings.byteCount, settings.sweep?.largest ?? 0)
        packet = EchoPacket(settings.request, isIPv4: isIPv4, identifier: sentIdentifier, pattern: settings.pattern, byteCount: byteCount, capacity: capacity)
        interval = settings.isFlood ? 10_000_000 : UInt64(max(settings.intervalMilliseconds, 0)) * 1_000_000
        output.reserveCapacity(512)
    }

    /// 0 if anybody answered.
    package var exitCode: Int32 { received > 0 ? 0 : 2 }
    /// Whether what was asked for has come.
    package var isSatisfied: Bool { settings.endsWithReply && received > 0 || settings.sweep == nil && settings.count > 0 && received >= settings.count }
    /// When the next turn is.
    package var due: UInt64 { last &+ interval }

    // MARK: Sending

    /// ping6's: `PING6(56=40+8+8 bytes) source --> destination`.
    package mutating func appendGreeting(from source: Endpoint) {
        output.append(ascii: "PING6(")
        if let sweep = settings.sweep {
            output.append(ascii: "40+8+[")
            output.append(asciiDecimal: sweep.smallest)
            output.append(ascii: "...")
            output.append(asciiDecimal: sweep.largest)
            output.append(ascii: "]")
        } else {
            output.append(asciiDecimal: ControlMessage6.packetHeaderByteCount + EchoPacket.headerByteCount + settings.byteCount)
            output.append(ascii: "=40+8+")
            output.append(asciiDecimal: settings.byteCount)
        }
        output.append(ascii: " bytes) ")
        output.append(source)
        output.append(ascii: " --> ")
        output.append(destination)
        output.append(ascii: "\n")
    }

    /// ping's: `PING host (address)…`.
    package mutating func appendGreeting(source: [UInt8]?) {
        output.append(ascii: "PING ")
        output += host
        output.append(ascii: " (")
        output.append(destination)
        output.append(ascii: ")")
        if let source {
            output.append(ascii: " from ")
            output += source
        }
        output.append(ascii: ": ")
        if let sweep = settings.sweep {
            output.append(ascii: "(")
            output.append(asciiDecimal: sweep.smallest)
            output.append(ascii: " ... ")
            output.append(asciiDecimal: sweep.largest)
            output.append(ascii: ")")
        } else {
            output.append(asciiDecimal: settings.byteCount)
        }
        output.append(ascii: " data bytes\n")
    }

    /// Makes ``packet`` the next one.
    public mutating func prepare(at time: WallTime) {
        stamp = packet.prepare(number: transmitted, time: time, isTimestamp: settings.request == .timestamp)
        departures[transmitted % Self.departureCount] = Departure()
        isTiming = packet.hasStamp
    }

    /// After ``packet`` was handed to the system.
    ///
    /// - Parameters:
    ///   - time: From just before that.
    ///   - byteCount: How much was: more than the message where the IP header is ours.
    ///   - failed: Whether the system didn't take it. (It counts as sent.)
    public mutating func didSend(at time: UInt64, _ wallTime: WallTime, byteCount: Int, failed: Bool) {
        departures[transmitted % Self.departureCount] = Departure(number: transmitted, time: time, stamp: stamp)
        if !failed, settings.showsRequests, !settings.isFlood {
            if settings.showsTime { append(timeOfDay: wallTime) }
            output.append(asciiDecimal: byteCount)
            output.append(ascii: " bytes to ")
            output.append(destination)
            output.append(ascii: isIPv4 ? ": icmp_seq=" : ", icmp_seq=")
            output.append(asciiDecimal: transmitted & 0xFFFF)
            if settings.showsIdentifier {
                output.append(ascii: " icmp_id=")
                output.append(asciiDecimal: Int(identifier))
            }
            output.append(ascii: "\n")
        }
        transmitted += 1
        transmittedOfSize += 1
        if settings.isFlood, !settings.isQuiet { output.append(ascii: ".") }
    }

    /// Starts the interval anew.
    public mutating func restart(at time: UInt64) { last = time }

    /// What there is to do when the interval is over (for a flood, after every answer too).
    package mutating func turn() -> Turn {
        if let sweep = settings.sweep, transmittedOfSize >= max(settings.count, 1) {
            byteCount += sweep.step
            guard byteCount <= sweep.largest else { return .end }
            packet.setByteCount(byteCount)
            transmittedOfSize = 0
        }
        if settings.sweep != nil || settings.count == 0 || transmitted < settings.count { return .send }
        if isAlmostDone { return .end }
        isAlmostDone = true
        // Twice the longest there was, in whole seconds.
        interval = received > 0 ? max(longest / 500_000_000, 1) * 1_000_000_000 : UInt64(max(settings.waitMilliseconds, 0)) * 1_000_000
        return .wait
    }

    /// Ends a turn: says so if one more packet than ever before has had no answer.
    package mutating func endTurn(at time: UInt64, _ wallTime: WallTime) {
        last = time
        let missing = transmitted - received - 1
        guard missing > mostMissing else { return }
        mostMissing = missing
        if settings.ringsForLosses { output.append(ascii: "\u{7}") }
        guard !settings.isQuiet else { return }
        if settings.showsTime { append(timeOfDay: wallTime) }
        output.append(ascii: "Request timeout for icmp_seq ")
        output.append(asciiDecimal: (transmitted - 2) & 0xFFFF)
        output.append(ascii: "\n")
    }

    // MARK: Receiving

    /// Takes what a socket has received: an IPv4 packet, its header and all, or an ICMPv6 message.
    ///
    /// - Parameters:
    ///   - time: Now, by the clock of ``didSend(at:_:byteCount:failed:)``.
    ///   - wallTime: And by the other.
    ///   - describe: An address with its name.
    /// - Returns: `false` if it's too short to be anything.
    public mutating func receive(_ bytes: borrowing RawSpan, _ envelope: Envelope, now time: UInt64, _ wallTime: WallTime, describe: (Endpoint) -> [UInt8]) -> Bool {
        guard bytes.byteCount >= (isIPv4 ? 20 : 0) else { return false }
        let headerByteCount = isIPv4 ? Int(bytes.byte(at: 0) & 0xF) * 4 : 0
        guard bytes.byteCount >= headerByteCount + EchoPacket.headerByteCount else { return false }
        let message = bytes.extracting(headerByteCount...)
        if message.byte(at: 0) == replyType {
            // Somebody else's.
            guard message.integer(at: 4, byteCount: 2, .littleEndian) == UInt64(sentIdentifier), receiveReply(message, bytes, envelope, now: time, wallTime, describe) else { return true }
        } else {
            guard settings.showsEverything || !settings.hidesErrors && isAboutOurs(message) else { return true }
            if settings.showsTime { append(timeOfDay: wallTime) }
            output.append(asciiDecimal: message.byteCount)
            output.append(ascii: " bytes from ")
            output += describe(envelope.sender)
            output.append(ascii: ": ")
            if isIPv4 { output.append(controlMessage: message) } else { output.append(controlMessage6: message) }
        }
        if isIPv4 { appendOptions(bytes.extracting(..<max(headerByteCount, 20)), describe) }
        if !settings.isFlood { output.append(ascii: "\n") }
        return true
    }

    /// Whether an error has the beginning of a packet that this run sent.
    private func isAboutOurs(_ message: borrowing RawSpan) -> Bool {
        guard isIPv4 else { return ControlMessage6.isError(message, aboutRequestTo: destination.address, identifier: sentIdentifier) }
        // The error's header, ours of IP, and ours of ICMP. (What's in front of that isn't said to have options.)
        guard message.byteCount >= 8 + 20 + 8 else { return false }
        return message.integer(at: 8 + 16, byteCount: 4, .bigEndian) == UInt64(destination.address.value) && message.byte(at: 8 + 9) == 1
            && message.byte(at: 8 + 20) == PingSettings.Request.echo.rawValue && message.integer(at: 8 + 20 + 4, byteCount: 2, .littleEndian) == UInt64(sentIdentifier)
    }

    /// (Inlined, so that the envelope isn't copied for it.)
    ///
    /// - Returns: Whether it's shown.
    @inline(__always)
    private mutating func receiveReply(
        _ message: borrowing RawSpan, _ bytes: borrowing RawSpan, _ envelope: Envelope, now time: UInt64, _ wallTime: WallTime, _ describe: (Endpoint) -> [UInt8]
    ) -> Bool {
        let arrival = envelope.arrival
        let number = Int(message.integer(at: 6, byteCount: 2, .bigEndian)), index = number % Self.departureCount, departure = departures[index]
        let dataOffset = packet.dataOffset, dataByteCount = max(message.byteCount - dataOffset, 0), isKnown = departure.number >= 0 && departure.number & 0xFFFF == number
        var milliseconds = 0.0
        if isTiming {
            // (ping wants eight bytes more than there have to be; ping6 doesn't.)
            if dataByteCount >= (isIPv4 ? 16 : EchoPacket.stampByteCount) {
                let stamp = message.integer(at: dataOffset, byteCount: 8, .bigEndian)
                if isKnown, stamp == departure.stamp, arrival >= departure.time {
                    milliseconds = Double(arrival - departure.time) / 1_000_000
                    longest = max(longest, arrival - departure.time)
                } else {
                    // Not one we know: all there is to go by is what it says, as in ping.
                    // (With its microseconds as C has them, whatever they are.)
                    var seconds = wallTime.seconds - Int(stamp >> 32), microseconds = Int32(truncatingIfNeeded: wallTime.microseconds) &- Int32(truncatingIfNeeded: stamp)
                    if microseconds < 0 { (seconds, microseconds) = (seconds - 1, microseconds &+ 1_000_000) }
                    milliseconds = Double(seconds) * 1000 + Double(microseconds) / 1000 - Double(time > arrival ? time - arrival : 0) / 1_000_000
                }
                times.add(milliseconds)
            } else {
                isTiming = false
            }
        }
        if departure.isAnswered { repeated += 1 } else {
            received += 1
            departures[index].isAnswered = true
        }
        if settings.isQuiet { return false }
        if settings.hidesLate, milliseconds > Double(settings.waitMilliseconds) {
            late += 1
            return false
        }
        if settings.isFlood {
            output.append(ascii: "\u{8}")
            return true
        }

        if settings.showsTime { append(timeOfDay: wallTime) }
        output.append(asciiDecimal: message.byteCount)
        output.append(ascii: " bytes from ")
        output.append(envelope.sender)
        output.append(ascii: isIPv4 ? ": icmp_seq=" : ", icmp_seq=")
        output.append(asciiDecimal: number)
        if settings.showsIdentifier {
            output.append(ascii: " icmp_id=")
            output.append(asciiDecimal: Int(identifier))
        }
        if isIPv4 {
            output.append(ascii: " ttl=")
            output.append(asciiDecimal: Int(bytes.byte(at: 8)))
        } else if let hopLimit = envelope.hopLimit {
            output.append(ascii: " hlim=")
            output.append(asciiDecimal: Int(hopLimit))
        }
        if isTiming {
            output.append(ascii: " time=")
            output.append(asciiDecimal: milliseconds, fractionDigits: 3)
            output.append(ascii: " ms")
        }
        if let headerTrafficClass = envelope.headerTrafficClass {
            output.append(ascii: " tclass=")
            output.append(asciiDecimal: Int(headerTrafficClass))
        }
        if let trafficClass = envelope.trafficClass {
            output.append(ascii: isIPv4 ? " tc=" : " sotc=")
            output.append(asciiDecimal: Int(trafficClass))
        }
        if departure.isAnswered, !hidesDuplicates { output.append(ascii: " (DUP!)") }
        if settings.ringsForReplies { output.append(ascii: "\u{7}") }
        if message.byteCount >= dataOffset { appendFields(message, describe) }

        var sentByteCount = byteCount
        if let sweep = settings.sweep { sentByteCount = sweep.smallest + (isKnown ? departure.number : number) / max(settings.count, 1) * sweep.step }
        // (An IPv6 header is always as long, and it isn't here.)
        let expected = (isIPv4 ? 20 : ControlMessage6.packetHeaderByteCount) + dataOffset + sentByteCount
        let totalByteCount = isIPv4 ? bytes.byteCount : ControlMessage6.packetHeaderByteCount + message.byteCount
        if totalByteCount != expected {
            output.append(ascii: "\nwrong total length ")
            output.append(asciiDecimal: totalByteCount)
            output.append(ascii: " instead of ")
            output.append(asciiDecimal: expected)
        }
        if dataByteCount > 0 { compare(message, sentByteCount: sentByteCount) }
        return true
    }

    /// The mask, or the times, that were asked for.
    private mutating func appendFields(_ message: borrowing RawSpan, _ describe: (Endpoint) -> [UInt8]) {
        func word(_ index: Int, _ message: borrowing RawSpan) -> UInt32 { UInt32(message.integer(at: 8 + 4 * index, byteCount: 4, .bigEndian)) }
        switch settings.request {
        case .echo: break
        case .mask:
            output.append(ascii: " mask=")
            output += describe(Endpoint(IPAddress(ipv4: word(0, message))))
        case .timestamp:
            output.append(ascii: " tso=")
            output.append(networkTime: word(0, message))
            output.append(ascii: " tsr=")
            output.append(networkTime: word(1, message))
            output.append(ascii: " tst=")
            output.append(networkTime: word(2, message))
        }
    }

    private mutating func compare(_ message: borrowing RawSpan, sentByteCount: Int) {
        let data = message.extracting(packet.dataOffset...)
        guard let index = packet.firstDifference(in: data, of: sentByteCount) else { return }
        let sent = packet.bytesAfterHeader(packet.dataOffset - EchoPacket.headerByteCount + sentByteCount)
        output.append(ascii: "\nwrong data byte #")
        output.append(asciiDecimal: index)
        output.append(ascii: " should be 0x")
        output.append(hexadecimal: UInt32(sentByteCount < EchoPacket.stampByteCount ? 0 : sent[packet.dataOffset + index]))
        output.append(ascii: " but was 0x")
        output.append(hexadecimal: UInt32(data.byte(at: index)))
        output.append(ascii: "\ncp:")
        let fields = message.extracting(EchoPacket.headerByteCount...)
        for index in 0..<min(sentByteCount, fields.byteCount) { output.append(dumped: fields.byte(at: index), at: index) }
        output.append(ascii: "\ndp:")
        for (index, byte) in sent.prefix(sentByteCount).enumerated() { output.append(dumped: byte, at: index) }
    }

    // MARK: Telling

    /// `HH:MM:SS.microseconds `, here.
    private mutating func append(timeOfDay time: WallTime) {
        let seconds = (time.seconds + zoneOffset) % 86400
        output.append(clock: seconds)
        output.append(ascii: ".")
        output.append(asciiDecimal: time.microseconds, minimumWidth: 6)
        output.append(ascii: " ")
    }

    /// How it stands, for SIGINFO.
    package var status: [UInt8] {
        var text: [UInt8] = []
        text.append(ascii: "\r")
        text.append(asciiDecimal: received)
        text.append(ascii: "/")
        text.append(asciiDecimal: transmitted)
        text.append(ascii: " packets received (")
        text.append(asciiDecimal: transmitted > 0 ? Double(received) * 100 / Double(transmitted) : 0, fractionDigits: 1)
        text.append(ascii: "%)")
        if received > 0, isTiming, times.count > 0 {
            for (value, name) in [(times.least, " min /"), (times.mean, " avg /"), (times.most, " max")] {
                text.append(ascii: " ")
                text.append(asciiDecimal: value, fractionDigits: 3)
                text += name.utf8
            }
        }
        text.append(ascii: "\n")
        return text
    }

    package mutating func appendStatistics() {
        output.append(ascii: "\n--- ")
        output += host
        output.append(ascii: " ping statistics ---\n")
        output.append(asciiDecimal: transmitted)
        output.append(ascii: " packets transmitted, ")
        output.append(asciiDecimal: received)
        output.append(ascii: " packets received, ")
        if repeated > 0 {
            output.append(ascii: "+")
            output.append(asciiDecimal: repeated)
            output.append(ascii: " duplicates, ")
        }
        if received > transmitted {
            output.append(ascii: "-- somebody's printing up packets!")
        } else if transmitted > 0 {
            output.append(asciiDecimal: Double(transmitted - received) * 100 / Double(transmitted), fractionDigits: 1)
            output.append(ascii: "% packet loss")
        }
        if late > 0 {
            output.append(ascii: ", ")
            output.append(asciiDecimal: late)
            output.append(ascii: " packets out of wait time")
        }
        output.append(ascii: "\n")
        guard received > 0, isTiming, times.count > 0 else { return }
        output.append(ascii: "round-trip min/avg/max/stddev = ")
        for (index, value) in [times.least, times.mean, times.most, times.deviation].enumerated() {
            if index > 0 { output.append(ascii: "/") }
            output.append(asciiDecimal: value, fractionDigits: 3)
        }
        output.append(ascii: " ms\n")
    }
}

/// What the round trips come to, in milliseconds, without keeping them (Welford's way, which doesn't subtract two large sums).
struct RoundTrips {
    private(set) var count = 0
    private(set) var least = Double.infinity, most = -Double.infinity, mean = 0.0
    private var squares = 0.0

    var deviation: Double { count > 0 ? (squares / Double(count)).squareRoot() : 0 }

    mutating func add(_ time: Double) {
        count += 1
        least = min(least, time)
        most = max(most, time)
        let difference = time - mean
        mean += difference / Double(count)
        squares += difference * (time - mean)
    }
}
