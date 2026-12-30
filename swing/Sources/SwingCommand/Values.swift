internal import Bytes
internal import BytesCommandLine
internal import BytesSockets
internal import Darwin

/// Options' values as ping reads them: with C's functions, and so with all that those take (` 5`, `+5`, `0x10`, `010`, `-1` as the largest number).
enum Values {
    /// A number, and whether that's all there was.
    private static func unsigned(_ text: String) -> (number: UInt, isWhole: Bool) { CNumber.unsigned(text, base: 0).map { ($0.value, $0.rest.isEmpty) } ?? (0, false) }

    static func count(_ text: String) throws(PingFailure) -> Int {
        let (number, isWhole) = unsigned(text)
        guard isWhole, number > 0, number <= Int.max else { throw PingFailure("invalid count of packets to transmit: `\(text)'") }
        return Int(number)
    }

    /// (Of its lower 32 bits, which can be negative.)
    static func size(_ text: String) throws(PingFailure) -> Int {
        let (number, isWhole) = unsigned(text)
        guard isWhole else { throw PingFailure("invalid packet size: `\(text)'") }
        return Int(Int32(truncatingIfNeeded: number))
    }

    /// (ping takes what's 0 in 32 bits, or less, and never ends.)
    static func increment(_ text: String) throws(PingFailure) -> Int {
        let (number, isWhole) = unsigned(text), increment = Int32(truncatingIfNeeded: number)
        guard isWhole, increment > 0 else { throw PingFailure("invalid increment size: `\(text)'") }
        return Int(increment)
    }

    static func hops(_ text: String, _ name: String) throws(PingFailure) -> Int32 {
        let (number, isWhole) = unsigned(text)
        guard isWhole, number <= 255 else { throw PingFailure("invalid \(name): `\(text)'") }
        return Int32(number)
    }

    static func preload(_ text: String, isRoot: Bool = isRoot) throws(PingFailure) -> Int {
        let (number, isWhole) = unsigned(text)
        guard isWhole, number <= Int32.max else { throw PingFailure("invalid preload value: `\(text)'") }
        guard isRoot else { throw .notPermitted("-l flag") }
        return Int(number)
    }

    /// (What comes after the number isn't looked at.)
    static func timeout(_ text: String) throws(PingFailure) -> UInt32 {
        let number = unsigned(text).number
        guard number >= 1, number != .max else { throw PingFailure("invalid timeout: `\(text)'") }
        guard number <= 3600 else { throw PingFailure("invalid timeout: `\(text)' > 3600") }
        return UInt32(number)
    }

    static func milliseconds(_ text: String, scale: Double) throws(PingFailure) -> Int32 {
        guard let (number, rest) = CNumber.double(text), rest.isEmpty, !(number * scale > Double(Int32.max)) else { throw PingFailure("invalid timing interval: `\(text)'") }
        // (As the processor converts: what isn't a number is 0, what's too small the smallest.)
        return number.isNaN ? 0 : Int32(max(number * scale, Double(Int32.min)))
    }

    static func interval(_ text: String, isRoot: Bool = isRoot) throws(PingFailure) -> Int32 {
        let interval = try milliseconds(text, scale: 1000)
        guard isRoot || interval >= 2 else { throw .notPermitted("-i interval too short") }
        return interval
    }

    static func address(_ text: String) -> in_addr? {
        var address = in_addr()
        // Unsafe: C reads the text and writes the address. Safe: a string comes with the zero after it.
        return unsafe inet_aton(text, &address) != 0 ? address : nil
    }

    /// Whether it's an IPv6 address, one with an interface (`fe80::1%en0`) too, whether or not that's there.
    static func isIPv6Address(_ text: String) -> Bool {
        let address = Array(text.utf8.prefix { $0 != UInt8(ascii: "%") })
        return IPAddress(ipv6: address.span.bytes) != nil
    }

    static func multicastInterface(_ text: String) throws(PingFailure) -> in_addr {
        guard let address = address(text) else { throw PingFailure("invalid multicast interface: `\(text)'") }
        return address
    }

    /// IPv6's `-I`: an interface's name.
    static func multicastInterfaceIndex(_ text: String) throws(PingFailure) -> UInt32 {
        // Unsafe: C reads the text. Safe: a string comes with the zero after it.
        let index = unsafe if_nametoindex(text)
        guard index != 0 else { throw PingFailure("invalid multicast interface: `\(text)'") }
        return index
    }

    /// Up to sixteen bytes of hexadecimal digits; a last one alone is a byte.
    static func pattern(_ text: String) throws(PingFailure) -> [UInt8] {
        let digits = text.utf8.map { Character(UnicodeScalar($0)).hexDigitValue }
        guard !digits.isEmpty, !digits.contains(nil) else { throw PingFailure("patterns must be specified as hex digits") }
        return stride(from: 0, to: min(digits.count, 32), by: 2).map { UInt8($0 + 1 < digits.count ? digits[$0]! << 4 | digits[$0 + 1]! : digits[$0]!) }
    }

    // MARK: Classes of service

    /// XNU's `SO_TC_…`, which no public header has.
    private static let trafficClasses: [(String, Int32)] = [
        ("bk_sys", 100), ("bk", 200), ("be", 0), ("rd", 300), ("oam", 400), ("av", 500), ("rv", 600), ("vi", 700), ("vo", 800), ("ctl", controlClass),
    ]
    /// `SO_TC_CTL`, which ping's packets have unless told otherwise.
    static let controlClass: Int32 = 900

    private static let serviceTypes: [(String, Int32)] = [
        ("bk", NET_SERVICE_TYPE_BK), ("be", NET_SERVICE_TYPE_BE), ("vi", NET_SERVICE_TYPE_VI), ("sig", NET_SERVICE_TYPE_SIG), ("vo", NET_SERVICE_TYPE_VO),
        ("rv", NET_SERVICE_TYPE_RV), ("av", NET_SERVICE_TYPE_AV), ("oam", NET_SERVICE_TYPE_OAM), ("rd", NET_SERVICE_TYPE_RD),
    ]

    private static func number(_ text: String, _ names: [(String, Int32)], _ kind: String) throws(PingFailure) -> Int32 {
        let name = text.lowercased()
        if let known = names.first(where: { $0.0 == name }) { return known.1 }
        guard let (number, rest) = CNumber.signed(text, base: 0), rest.isEmpty else { throw PingFailure("bad \(kind): `\(text)'") }
        return Int32(truncatingIfNeeded: number)
    }

    static func trafficClass(_ text: String) throws(PingFailure) -> Int32 { try number(text, trafficClasses, "traffic class") }
    static func serviceType(_ text: String) throws(PingFailure) -> Int32 { try number(text, serviceTypes, "network service type") }

    /// The IP header's byte: a DSCP by its name, or any number up to 255.
    static func typeOfService(_ text: String) throws(PingFailure) -> UInt8 {
        switch text.lowercased() {
        case "df": return 0
        case "va": return 44 << 2
        default: break
        }
        if let known = DifferentiatedServices.trafficClass(named: text) { return known }
        let (number, isWhole) = unsigned(text)
        guard isWhole, number <= 255 else { throw PingFailure("invalid TOS: `\(text)'") }
        return UInt8(number)
    }

    /// Whether the system lets this process do what only root may.
    static let isRoot = getuid() == 0
}
