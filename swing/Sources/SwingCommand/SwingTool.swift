internal import Bytes
internal import BytesSockets
internal import Darwin
internal import FileBytes
internal import SwingCore

/// The program: a command line in, an exit code out.
package enum SwingTool {
    /// Runs the command line and ends the process.
    package static func main() -> Never {
        // (One that's closed would be the socket, to whoever has something to say.)
        FileIO.openStandardDescriptors()
        // Unsafe: C's text. Safe: it ends in a zero, and is copied.
        let program = unsafe String(cString: getprogname())
        func complain(_ text: String) { put(text, STDERR_FILENO) }
        let arguments = unsafe Arguments(Array(CommandLine.arguments.dropFirst()), stopsAtOperand: getenv("POSIXLY_CORRECT") != nil, isRoot: Values.isRoot)
        do throws(PingFailure) {
            // (What's wrong before the end comes first.)
            let options = try Options.parsed(arguments.options)
            switch arguments.end {
            case .complete: break
            case .help:
                put(Help.text(program), STDOUT_FILENO)
                exit(EX_OK)
            case .version:
                put("swing \(SwingVersion.version) (\(SwingVersion.build))\n", STDOUT_FILENO)
                exit(EX_OK)
            case let .failure(failure): throw failure
            case let .unreadable(message):
                complain("\(program): \(message)\n\(Arguments.usage(program))")
                exit(EX_USAGE)
            }
            // (Until the loop takes it over it ends the process: a lookup can take longer.)
            var end = Deadline.none
            if let timeout = options.timeout {
                alarm(timeout)
                end = Deadline(after: UInt64(timeout) * 1_000_000_000, from: now())
            }
            var interfaceIndex: UInt32 = 0
            if let interface = options.interface {
                interfaceIndex = unsafe if_nametoindex(interface)
                guard interfaceIndex != 0 else { throw PingFailure("bad interface name", 1) }
            }
            guard arguments.operands.count == 1 else {
                complain(Arguments.usage(program))
                exit(EX_USAGE)
            }
            var run = try PingRun(options, arguments, host: arguments.operands[0], interfaceIndex: interfaceIndex, until: end, isRoot: Values.isRoot, program: program)
            exit(run.go())
        } catch {
            complain("\(program): \(error.message)\n")
            exit(error.exitCode)
        }
    }

    /// Writes all of a text, whatever comes of it.
    static func put(_ text: String, _ descriptor: Int32) { put([UInt8](text.utf8), descriptor) }

    static func put(_ bytes: [UInt8], _ descriptor: Int32) {
        var written = 0
        while written < bytes.count {
            switch write(bytes, from: &written, to: descriptor) {
            case 0, EINTR: break
            case EAGAIN: _ = waitForRoom(in: descriptor)
            default: return
            }
        }
    }

    /// Waits until a descriptor that somebody has set not to block takes more, as a write to any other does.
    ///
    /// (`/sbin/ping` doesn't, and loses what doesn't fit.)
    ///
    /// - Parameter signals: A queue whose events end the wait too, one that came before it as well.
    /// - Returns: Whether that has any.
    static func waitForRoom(in descriptor: Int32, orSignalIn signals: Int32 = -1) -> Bool {
        // (`poll` leaves out a descriptor below 0.)
        var entries = [pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0), pollfd(fd: signals, events: Int16(POLLIN), revents: 0)]
        // Unsafe: `poll` reads and writes the entries. Safe: it's given their number.
        guard unsafe poll(&entries, nfds_t(entries.count), -1) > 0 else { return false }
        // (Some devices can't be waited for: `/dev/tty` by that name.)
        if entries[0].revents & Int16(POLLNVAL) != 0 { usleep(10000) }
        return entries[1].revents != 0
    }

    /// Writes as many bytes as go at once.
    ///
    /// - Parameter written: How many went before, and with this.
    /// - Returns: 0, or the error: `EINTR` when a signal came first.
    static func write(_ bytes: [UInt8], from written: inout Int, to descriptor: Int32) -> Int32 {
        // Unsafe: `write` reads the bytes. Safe: it's told how many are left.
        let count = bytes.withUnsafeBytes { unsafe Darwin.write(descriptor, $0.baseAddress! + written, $0.count - written) }
        written += max(count, 0)
        return count < 0 ? errno : 0
    }
}

/// Both ends of a run, as names and addresses, and its socket.
private struct Ends: ~Copyable {
    private let socket: EchoSocket?
    let socketError: Int32
    let source: Names.Host?, destination: Names.Host

    /// With IPv4, unless something says IPv6: the options, the host's address, or that its name has only such addresses.
    static func find(_ host: String, _ options: Options, _ arguments: Arguments, isRoot: Bool) throws(PingFailure) -> Self {
        var isUnknown = false
        do throws(PingFailure) {
            return try Self(host, options, isIPv6: arguments.isPlainlyIPv6, isRoot: isRoot, isUnknown: &isUnknown)
        } catch {
            // (If it has others too, it's something else that's wrong.)
            guard arguments.isIPv6 == nil, !arguments.isPlainlyIPv6, isUnknown || (try? Names.find(host, isIPv6: false)) == nil, let destination = try? Names.find(host, isIPv6: true) else { throw error }
            try arguments.checkForIPv6()
            return try Self(host, known: destination, options, isIPv6: true, isRoot: isRoot, isUnknown: &isUnknown)
        }
    }

    /// - Parameters:
    ///   - known: The host's address, if it has been asked for.
    ///   - isUnknown: Set if it's the host that can't be found.
    private init(_ host: String, known: Names.Host? = nil, _ options: Options, isIPv6: Bool, isRoot: Bool, isUnknown: inout Bool) throws(PingFailure) {
        // (That there's none is told of only after the names.)
        let opened = EchoSocket(isIPv6: isIPv6, isRoot: isRoot), error = opened == nil ? errno : 0
        var source: Names.Host?
        if let text = options.source {
            let found = try Names.find(text, isIPv6: isIPv6)
            try opened?.bind(found.address)
            source = found
        }
        isUnknown = true
        let destination = if let known { known } else { try Names.find(host, isIPv6: isIPv6) }
        isUnknown = false
        (self.source, self.destination, socketError) = (source, destination, error)
        socket = opened
    }

    consuming func takeSocket() -> EchoSocket? { socket }
}

/// A run: the socket, the clock, and the signals of a ``PingSession``.
struct PingRun: ~Copyable {
    private var session: PingSession
    private var socket: EchoSocket
    private var names: Names
    private let options: Options
    /// `-t`'s. The alarm comes then too, but some milliseconds late: often after the next packet, which was due a moment later.
    private let end: Deadline
    private let isRoot: Bool
    private let program: String
    /// Signals have a queue of their own, for waits that packets don't end.
    private var signals: EventQueue, queue: EventQueue
    private var stopCount = 0
    /// What's being written.
    private var output: [UInt8] = []
    private let ticks = MachTicks()

    /// Checks everything, and asks for the host: in ping's order, so that what it says first is what this says.
    init(_ options: Options, _ arguments: Arguments, host: String, interfaceIndex: UInt32, until end: Deadline, isRoot: Bool, program: String) throws(PingFailure) {
        var settings = options.settings(isRoot: isRoot)
        self.options = options
        self.end = end
        self.isRoot = isRoot
        self.program = program
        if arguments.isPlainlyIPv6 { try arguments.checkForIPv6() }
        if options.mask, options.timestamp { throw PingFailure("ICMP_TSTAMP and ICMP_MASKREQ are exclusive.") }
        if settings.request != .echo, !settings.isQuiet { SwingTool.put(settings.request == .mask ? "ICMP_MASKREQ\n" : "ICMP_TSTAMP\n", STDOUT_FILENO) }
        // (IPv6 doesn't count its header.)
        let largest = 65535 - (arguments.isPlainlyIPv6 ? 0 : 20) - 8 - settings.request.fieldByteCount
        guard settings.byteCount <= largest else { throw PingFailure("packet size too large: \(settings.byteCount) > \(largest)") }
        guard settings.sweep?.largest ?? 0 <= largest else { throw PingFailure("sweep max size too large") }
        if let text = options.pattern {
            let pattern = try Values.pattern(text)
            settings.pattern = pattern
            if !settings.isQuiet { SwingTool.put("PATTERN: 0x\(String(hexadecimal: pattern.span.bytes))\n", STDOUT_FILENO) }
        }

        let ends = try Ends.find(host, options, arguments, isRoot: isRoot)
        let isIPv6 = ends.destination.address.family == AF_INET6, source = ends.source, destination = ends.destination, socketError = ends.socketError, isMulticast = Self.isMulticast(destination.address)
        if options.flood, options.interval != nil { throw PingFailure("-f and -i: incompatible options") }
        if options.flood, isMulticast { throw PingFailure("-f flag cannot be used with multicast destination") }
        if options.multicastInterface != nil || options.multicastInterfaceIndex != nil || options.noLoop || options.multicastTTL != nil, !isMulticast { throw PingFailure("-I, -L, -T flags cannot be used with unicast destination") }
        guard var socket = ends.takeSocket() else { throw PingFailure("socket", EX_OSERR, systemError: socketError) }
        guard let signals = EventQueue(), let queue = EventQueue() else { throw .system("kqueue") }
        func warn(_ message: String) { SwingTool.put("\(program): \(message)\n", STDERR_FILENO) }
        if isIPv6 {
            try socket.configureIPv6(options, arguments.services, interfaceIndex: interfaceIndex, to: destination.address, isRoot: isRoot, warn: warn)
        } else {
            try socket.configure(options, arguments.services, interfaceIndex: interfaceIndex, to: destination.address, from: source?.address, isRoot: isRoot, warn: warn)
        }
        if let sweep = settings.sweep {
            guard sweep.smallest < sweep.largest else { throw PingFailure("Maximum packet size must be greater than the minimum packet size") }
            guard settings.byteCount == 56 else { throw PingFailure("Packet size and ping sweep are mutually exclusive") }
        } else if options.sweepLargest != nil || options.sweepSmallest != nil || options.sweepStep != nil {
            throw PingFailure("Maximum sweep size must be specified")
        }
        socket.setBuffers(isRoot: isRoot)
        // (ping6 says where its packets come from; ping only where that was asked for.)
        let address = if let source { source.address } else if isIPv6 { try EchoSocket.source(for: destination.address, options, interfaceIndex: interfaceIndex) } else { nil as SocketAddress? }
        var names = Names(isNumeric: options.numeric)
        let origin = address.map { names.endpoint($0) }, target = names.endpoint(destination.address)

        self.socket = socket
        self.signals = signals
        self.queue = queue
        self.names = names
        session = PingSession(
            settings, host: destination.name, destination: target, identifier: UInt16(truncatingIfNeeded: getpid()),
            hidesDuplicates: isMulticast || Self.isBroadcast(destination.address), zoneOffset: settings.showsTime ? Self.zoneOffset() : 0
        )
        if isIPv6, let origin { session.appendGreeting(from: origin) } else { session.appendGreeting(source: source?.name) }
    }

    private static func isMulticast(_ address: SocketAddress) -> Bool {
        guard let address = address.internetAddress else { return false }
        return address.isInBlock(address.isIPv4 ? IPAddress(ipv4: 0xE000_0000) : IPAddress(ipv6: 0xFF << 120), prefixLength: address.isIPv4 ? 4 : 8)
    }

    /// Whether it's everybody's address, here or on a network of this machine's. (IPv6 has groups for that.)
    private static func isBroadcast(_ address: SocketAddress) -> Bool {
        guard address.family == AF_INET else { return false }
        if address.internetAddress == IPAddress(ipv4: INADDR_BROADCAST) { return true }
        return NetworkInterfaces.first { $0.address?.family == AF_INET && $0.broadcastAddress?.isSame(as: address) == true } != nil
    }

    private static func zoneOffset() -> Int {
        var time = Darwin.time(nil), local = unsafe tm()
        // Unsafe: reads the time and fills the structure. Safe: they're of the types it takes.
        return unsafe localtime_r(&time, &local) == nil ? 0 : local.tm_gmtoff
    }

    private static func wallTime() -> WallTime {
        var time = timeval()
        // Unsafe: fills the structure. Safe: it's the type it takes.
        _ = unsafe gettimeofday(&time, nil)
        return WallTime(seconds: time.tv_sec, microseconds: Int(time.tv_usec))
    }

    // MARK: The loop

    /// Sends and receives until it's over.
    ///
    /// - Returns: The exit code.
    mutating func go() -> Int32 {
        flush()
        // Whoever started this may have held signals back.
        var none = sigset_t()
        // Unsafe: C's sets. Safe: both calls take one of that type.
        _ = unsafe sigemptyset(&none)
        _ = unsafe sigprocmask(SIG_SETMASK, &none, nil)
        for signal in [SIGINT, SIGQUIT, SIGINFO] { signals.watchSignal(signal, interruptsCalls: true) }
        if options.timeout != nil { signals.watchSignal(SIGALRM, interruptsCalls: true) }
        queue.watchReading(signals.pollDescriptor, true)
        queue.watchReading(socket.descriptor, true)

        var datagram = DatagramReceiver(byteCount: 65535)
        for number in 0..<max(options.count.map { min($0, options.preload ?? 1) } ?? options.preload ?? 1, 1) where stopCount == 0 {
            send()
            // (There can be billions of them.)
            if number & 63 == 63 { takeSignals() }
        }
        session.restart(at: now())
        running: while stopCount == 0 {
            guard flush() else { return session.exitCode }
            for index in 0..<queue.wait(until: end.earlier(Deadline(time: session.due))) {
                guard case let .readable(descriptor)? = queue.event(at: index) else { continue }
                if descriptor != socket.descriptor {
                    takeSignals()
                } else {
                    receive(&datagram)
                    if session.isSatisfied { break running }
                }
            }
            let time = now()
            if !end.isNone, time >= end.time { break }
            guard stopCount == 0, options.flood || time >= session.due else { continue }
            switch session.turn() {
            case .send: send()
            case .wait: break
            case .end: break running
            }
            session.endTurn(at: now(), Self.wallTime())
        }
        session.appendStatistics()
        flush()
        return session.exitCode
    }

    private mutating func send() {
        let wallTime = Self.wallTime()
        session.prepare(at: wallTime)
        let time = now(), byteCount = socket.send(session.packet.message), error = errno
        if byteCount < 0 {
            if options.flood, error == ENOBUFS {
                // The system has no room left: a little later it has.
                usleep(20000)
                return
            }
            flush()
            warn("sendto: \(String(systemError: error))")
        }
        session.didSend(at: time, wallTime, byteCount: byteCount, failed: byteCount < 0)
    }

    private mutating func receive(_ datagram: inout DatagramReceiver) {
        let error = datagram.receive(from: socket.descriptor)
        guard error == 0 else {
            if error == EAGAIN { return }
            flush()
            return warn("recvmsg: \(String(systemError: error))")
        }
        let time = now(), arrival = datagram.arrival == 0 ? time : ticks.nanoseconds(datagram.arrival), sender = names.endpoint(datagram.sender)
        let envelope = Envelope(from: sender, arrival: arrival, trafficClass: datagram.trafficClass, hopLimit: datagram.hopLimit, headerTrafficClass: datagram.headerTrafficClass)
        let isWhole = session.receive(datagram.bytes, envelope, now: time, Self.wallTime()) { names.describe($0, signals) }
        guard !isWhole, options.verbose else { return }
        var address: [UInt8] = []
        address.append(sender)
        flush()
        warn("packet too short (\(datagram.bytes.byteCount) bytes) from \(String(decoding: address, as: UTF8.self)): \(String(systemError: errno))")
    }

    private mutating func takeSignals() {
        for index in 0..<signals.wait(until: Deadline(time: 0)) {
            guard case let .signal(signal)? = signals.event(at: index) else { continue }
            if signal == SIGINFO {
                flush()
                complain(session.status)
            } else {
                stopCount += 1
                // Whoever says it twice means it: what's still to be written may have nobody who reads it.
                if stopCount > 1 { _exit(session.exitCode) }
            }
        }
    }

    private mutating func warn(_ message: String) { complain([UInt8]("\(program): \(message)\n".utf8)) }

    /// Writes to the standard error, unless it takes nothing until the run is told to end.
    private mutating func complain(_ text: [UInt8]) {
        var written = 0
        while written < text.count {
            let error = SwingTool.write(text, from: &written, to: STDERR_FILENO)
            if hasWaited(after: error, STDERR_FILENO) ? stopCount > 0 : error != 0 { return }
        }
    }

    /// Takes the signals that ended a write, or waits for room or for one where there was none; any other error is for the caller.
    private mutating func hasWaited(after error: Int32, _ descriptor: Int32) -> Bool {
        guard error == EINTR || error == EAGAIN else { return false }
        if error == EINTR || SwingTool.waitForRoom(in: descriptor, orSignalIn: signals.pollDescriptor) { takeSignals() }
        return true
    }

    /// Writes what there is to say.
    ///
    /// - Returns: Whether somebody still reads.
    @discardableResult
    private mutating func flush() -> Bool {
        guard !session.output.isEmpty else { return true }
        // (Two arrays that take turns: neither is copied, and neither made anew.)
        swap(&output, &session.output)
        var written = 0, isRead = true
        while written < output.count {
            let error = SwingTool.write(output, from: &written, to: STDOUT_FILENO)
            guard error == 0 || hasWaited(after: error, STDOUT_FILENO) else {
                isRead = error != EPIPE
                break
            }
        }
        output.removeAll(keepingCapacity: true)
        return isRead
    }
}
