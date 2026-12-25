internal import BytesSockets
internal import Darwin
internal import SwingCore

/// Hosts' names and addresses, as ping asks for them: from `gethostbyname2` and `gethostbyaddr`, whose answers are the names that it shows.
struct Names {
    /// Of addresses already asked for; `nil` for one without a name.
    private var known: [UInt32: [UInt8]?] = [:]
    let isNumeric: Bool

    init(isNumeric: Bool) { self.isNumeric = isNumeric }

    /// A host's address, and its name as the system has it.
    static func find(_ host: String) throws(PingFailure) -> (address: in_addr, name: [UInt8]) {
        if let address = Values.address(host) { return (address, Array(host.utf8)) }
        // Unsafe: C's structure, whose name ends in a zero and whose list of addresses in a null. Safe: both are copied before anything else is asked.
        guard let entry = unsafe gethostbyname2(host, AF_INET) else {
            // (`h_errno` is a variable, which Swift doesn't let anybody read; the system's own copy is found by its name.)
            // Unsafe: a number by its address. Safe: it's C's `int`, and there for as long as the process.
            let error = unsafe dlsym(UnsafeMutableRawPointer(bitPattern: -2), "h_errno").map { unsafe $0.load(as: Int32.self) } ?? HOST_NOT_FOUND
            throw PingFailure("cannot resolve \(host): \(unsafe String(cString: hstrerror(error)))", EX_NOHOST)
        }
        guard unsafe entry.pointee.h_length == 4, let first = unsafe entry.pointee.h_addr_list[0] else { throw PingFailure("gethostbyname2 returned an illegal address", 1) }
        return unsafe (UnsafeRawPointer(first).loadUnaligned(as: in_addr.self), printable(entry.pointee.h_name))
    }

    /// Anybody can say anything about their names.
    private static func printable(_ name: UnsafePointer<CChar>) -> [UInt8] {
        // Unsafe: C's text. Safe: it ends in a zero.
        unsafe String(cString: name).utf8.map { 0x20..<0x7F ~= $0 ? $0 : UInt8(ascii: "?") }
    }

    /// `name (address)`, or the address alone.
    ///
    /// - Parameter signals: Ends the wait for an answer.
    mutating func describe(_ address: UInt32, _ signals: borrowing EventQueue) -> [UInt8] {
        var text: [UInt8] = []
        text.append(address: address)
        guard !isNumeric else { return text }
        if known[address] == nil {
            let network = address.bigEndian
            func ask() -> [UInt8]? {
                var network = network
                // Unsafe: C reads the address and gives a structure, whose name ends in a zero. Safe: it's told the size, and the name is copied.
                guard let entry = unsafe gethostbyaddr(&network, 4, AF_INET) else { return nil }
                return unsafe Self.printable(entry.pointee.h_name)
            }
            if let call = BlockingCall(ask) {
                guard waitUntilReadable([call.descriptor, signals.pollDescriptor], .none)[0] else { return text }
                if known.count >= 256 { known = [:] }
                known[address] = .some(call.result!)
            } else {
                known[address] = .some(ask())
            }
        }
        guard let name = known[address]! else { return text }
        return name + Array(" (".utf8) + text + [UInt8(ascii: ")")]
    }
}
