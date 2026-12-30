internal import BytesCommandLine
internal import Darwin

/// `-k` and `-K`, which have a say in each other in their order.
enum Service: Equatable {
    case sendsWithMessage, receivesWithMessage
    case trafficClass(Int32), serviceType(Int32)

    /// - Parameter text: `k` or `K`, and its value.
    init(_ text: String) throws(PingFailure) {
        let value = String(text.dropFirst()), isClass = text.first == "k"
        switch value.lowercased() {
        case "sendmsg": self = .sendsWithMessage
        case "recvmsg" where isClass: self = .receivesWithMessage
        default: self = try isClass ? .trafficClass(Values.trafficClass(value)) : .serviceType(Values.serviceType(value))
        }
    }
}

/// The command line as `getopt_long` reads it for ping, spelled so that the parser reads it the same way: `--count=4` for `-c4`, up to the first thing that
/// ends it.
package struct Arguments: Equatable {
    package enum End: Equatable {
        case complete
        /// swing's own two, which ping doesn't know.
        case help, version
        /// It can't be read: `getopt`'s line about it. The usage follows.
        case unreadable(String)
        /// An option that isn't allowed here.
        case failure(PingFailure)
    }

    package var options: [String] = []
    package var operands: [String] = []
    package var end = End.complete
    var services: [Service] = []
    /// `-4` or `-6`, the last of them; `nil` without either.
    package var isIPv6: Bool?
    /// The first option that means nothing for IPv6, by its letter.
    package var onlyIPv4: Character?

    /// Whether it's IPv6 before anybody has been asked for an address: a name can still turn out to have only those.
    package var isPlainlyIPv6: Bool { isIPv6 ?? operands.first.map(Values.isIPv6Address) ?? false }

    /// ping's letters, and the parser's names for them; and swing's own two, which ping doesn't know. (Two are one option: the last of them counts.)
    private static let names: [(letter: Character, name: String, hasValue: Bool)] = [
        ("4", "ipv4", false), ("6", "ipv6", false), ("A", "bell-losses", false), ("a", "bell-replies", false), ("B", "interface", true), ("b", "interface", true), ("C", "no-cellular", false), ("c", "count", true),
        ("D", "dont-fragment", false), ("d", "debug", false), ("f", "flood", false), ("G", "sweep-largest", true), ("g", "sweep-smallest", true), ("h", "sweep-step", true),
        ("I", "multicast-interface", true), ("i", "interval", true), ("k", "traffic-class", true), ("K", "service-type", true), ("L", "no-loop", false), ("l", "preload", true),
        ("M", "message", true), ("m", "ttl", true), ("n", "numeric", false), ("o", "once", false), ("P", "policy", true), ("p", "pattern", true), ("Q", "hide-errors", false),
        ("q", "quiet", false), ("R", "record-route", false), ("r", "dont-route", false), ("S", "source", true), ("s", "size", true), ("T", "multicast-ttl", true),
        ("t", "timeout", true), ("v", "verbose", false), ("W", "wait", true), ("z", "tos", true),
    ]
    private static let known = names.map { CommandLineReader.Option(nil, $0.letter, $0.hasValue ? .required : .none) }
        + ["apple-connect", "apple-time", "apple-print-id", "apple-print-request", "help", "version"].map { CommandLineReader.Option($0) }

    /// - Parameter stopsAtOperand: Whether options end at the first argument that isn't one: `POSIXLY_CORRECT`.
    package init(_ arguments: [String], stopsAtOperand: Bool = false, isRoot: Bool) {
        var reader = CommandLineReader(arguments, Self.known, stopsAtOperand: stopsAtOperand)
        while end == .complete, let item = reader.next() {
            switch item {
            case let .operand(text): operands.append(text)
            case let .unreadable(message): end = .unreadable(message)
            case let .option(option, value):
                let name = option.name ?? Self.names.first { $0.letter == option.letter }!.name
                if ["message", "record-route", "dont-route", "dont-fragment", "policy"].contains(name), onlyIPv4 == nil { onlyIPv4 = option.letter }
                switch name {
                case "help": end = .help
                case "version": end = .version
                case "ipv4", "ipv6": isIPv6 = name == "ipv6"
                // Taken, and nothing else.
                case "policy", "record-route": break
                case "flood" where !isRoot: end = .failure(.notPermitted("-f flag"))
                case "traffic-class", "service-type", "message":
                    do throws(PingFailure) {
                        if name == "message" { try options.append(Self.message(value!)) } else { try services.append(Service("\(option.letter!)\(value!)")) }
                    } catch {
                        end = .failure(error)
                    }
                default: options.append(value.map { "--\(name)=\($0)" } ?? "--\(name)")
                }
            }
        }
        // IPv4 names an interface by its address, IPv6 by its name.
        let interface = "--multicast-interface="
        if isPlainlyIPv6 { options = options.map { $0.hasPrefix(interface) ? "--multicast-interface-name=\($0.dropFirst(interface.count))" : $0 } }
    }

    /// - Throws: That there's an option which IPv6 has nothing for.
    func checkForIPv6() throws(PingFailure) {
        guard let letter = onlyIPv4 else { return }
        throw PingFailure("-\(letter): not an option for IPv6")
    }

    /// `-M`: the first letter counts. (Where there's none, ping's line ends there: it writes C's zero for it.)
    private static func message(_ text: String) throws(PingFailure) -> String {
        switch text.first {
        case "m", "M": "--mask"
        case "t", "T": "--timestamp"
        case let letter: throw PingFailure("invalid message: `\(letter.map { "\($0)'" } ?? "")")
        }
    }

    /// ping's, under whatever name the program was started.
    package static func usage(_ program: String) -> String {
        """
        usage: \(program) [-AaDdfnoQqRrv] [-c count] [-G sweepmaxsize]
                    [-g sweepminsize] [-h sweepincrsize] [-i wait]
                    [-l preload] [-M mask | time] [-m ttl] [-p pattern]
                    [-S src_addr] [-s packetsize] [-t timeout][-W waittime]
                    [-z tos] host
               \(program) [-AaDdfLnoQqRrv] [-c count] [-I iface] [-i wait]
                    [-l preload] [-M mask | time] [-m ttl] [-p pattern] [-S src_addr]
                    [-s packetsize] [-T ttl] [-t timeout] [-W waittime]
                    [-z tos] mcast-group
        Apple specific options (to be specified before mcast-group or host like all options)
                    -b boundif           # bind the socket to the interface
                    -k traffic_class     # set traffic class socket option
                    -K net_service_type  # set traffic class socket options
                    --apple-connect      # call connect(2) in the socket
                    --apple-time         # display current time
                    --apple-print-id     # display echo ID
                    --apple-print-req    # display echo request

        """
    }
}
