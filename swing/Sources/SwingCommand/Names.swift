internal import Bytes
internal import BytesSockets
internal import Darwin
internal import SwingCore

/// Hosts' names and addresses, as ping asks for them: from `gethostbyname2` and `gethostbyaddr`, whose answers are the names that it shows.
struct Names {
    /// Of addresses already asked for; `nil` for one without a name.
    private var known: [Endpoint: [UInt8]?] = [:]
    /// The interface that the last address counted on, so that a packet doesn't ask for its name anew.
    private var scope: UInt32 = 0, zone: [UInt8] = []
    let isNumeric: Bool

    init(isNumeric: Bool) { self.isNumeric = isNumeric }

    /// An address, and the name that it was asked for by, as the system has it.
    typealias Host = (address: SocketAddress, name: [UInt8])

    static func find(_ host: String, isIPv6: Bool) throws(PingFailure) -> Host {
        let text = Array(host.utf8)
        if !isIPv6, let address = Values.address(host) { return (SocketAddress(v4: address, port: 0), text) }
        if isIPv6, Values.isIPv6Address(host) {
            // (For a name that no interface has some addresses come back without one.)
            guard let address = SocketAddress(numeric: text, port: 0), address.scope != 0 || !text.contains(UInt8(ascii: "%")) else { throw PingFailure("cannot resolve \(host): no such interface", EX_NOHOST) }
            return (address, text)
        }
        let family = isIPv6 ? AF_INET6 : AF_INET
        // Unsafe: C's structure, whose name ends in a zero and whose list of addresses in a null. Safe: both are copied before anything else is asked.
        guard let entry = unsafe gethostbyname2(host, family) else {
            // (`h_errno` is a variable, which Swift doesn't let anybody read; the system's own copy is found by its name.)
            // Unsafe: a number by its address. Safe: it's C's `int`, and there for as long as the process.
            let error = unsafe dlsym(UnsafeMutableRawPointer(bitPattern: -2), "h_errno").map { unsafe $0.load(as: Int32.self) } ?? HOST_NOT_FOUND
            throw PingFailure("cannot resolve \(host): \(unsafe String(cString: hstrerror(error)))", EX_NOHOST)
        }
        guard unsafe entry.pointee.h_length == (isIPv6 ? 16 : 4), let first = unsafe entry.pointee.h_addr_list[0] else { throw PingFailure("gethostbyname2 returned an illegal address", 1) }
        let name = unsafe printable(entry.pointee.h_name)
        guard isIPv6 else { return unsafe (SocketAddress(v4: UnsafeRawPointer(first).loadUnaligned(as: in_addr.self), port: 0), name) }
        let address = unsafe SocketAddress(v6: UnsafeRawPointer(first).loadUnaligned(as: in6_addr.self), port: 0)
        guard address.isLinkLocal, let value = address.internetAddress?.value else { return (address, name) }
        // The structure has no place for the interface that such an address counts on: its number is in the third and fourth byte, as BSD's systems keep it.
        // (`getaddrinfo` has a place, but takes five seconds for a `.local` name that has only IPv6 addresses.)
        return (SocketAddress(IPAddress(ipv6: value & ~(0xFFFF << 96)), port: 0, scope: UInt32(value >> 96 & 0xFFFF)), name)
    }

    /// Anybody can say anything about their names.
    private static func printable(_ name: UnsafePointer<CChar>) -> [UInt8] {
        // Unsafe: C's text. Safe: it ends in a zero.
        unsafe String(cString: name).utf8.map { 0x20..<0x7F ~= $0 ? $0 : UInt8(ascii: "?") }
    }

    /// An address as a session has it.
    mutating func endpoint(_ address: SocketAddress) -> Endpoint {
        let internetAddress = address.internetAddress ?? IPAddress(ipv4: 0), scope = address.scope
        guard scope != 0 else { return Endpoint(internetAddress) }
        if scope != self.scope { (self.scope, zone) = (scope, Array((NetworkInterfaces.name(of: scope) ?? "\(scope)").utf8)) }
        return Endpoint(internetAddress, zone: zone)
    }

    /// `name (address)`, or the address alone.
    ///
    /// - Parameter signals: Ends the wait for an answer.
    mutating func describe(_ endpoint: Endpoint, _ signals: borrowing EventQueue) -> [UInt8] {
        var text: [UInt8] = []
        text.append(endpoint)
        guard !isNumeric else { return text }
        if known[endpoint] == nil {
            let network = endpoint.address.bytes
            @Sendable func ask() -> [UInt8]? {
                // Unsafe: C reads the address and gives a structure, whose name ends in a zero. Safe: it's told the size, and the name is copied.
                let entry = network.withUnsafeBytes { unsafe gethostbyaddr($0.baseAddress!, socklen_t($0.count), $0.count == 4 ? AF_INET : AF_INET6) }
                return unsafe entry.map { unsafe Self.printable($0.pointee.h_name) }
            }
            if let call = BlockingCall(ask) {
                guard waitUntilReadable([call.descriptor, signals.pollDescriptor], .none)[0] else { return text }
                if known.count >= 256 { known = [:] }
                known[endpoint] = .some(call.takeResult()!)
            } else {
                known[endpoint] = .some(ask())
            }
        }
        guard let name = known[endpoint]! else { return text }
        return name + Array(" (".utf8) + text + [UInt8(ascii: ")")]
    }
}
