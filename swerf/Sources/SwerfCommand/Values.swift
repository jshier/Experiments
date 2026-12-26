internal import BytesCommandLine
internal import BytesSockets
internal import SwerfCore

/// A value that an option can't have: what iperf3 says about it.
package struct ParameterFailure: Error, Equatable {
    package let message: String

    init(_ message: String) { self.message = message }
    init(_ code: TestFailure.Code) { message = TestFailure(code).message }

    static func unit(_ text: String) -> Self { Self("invalid unit value or suffix: '\(text)'") }

    /// A value's conversion, for the parser.
    static func recording<Value>(_ convert: @escaping @Sendable (String) throws(ParameterFailure) -> Value) -> @Sendable (String) throws -> Value { ValueFailures.recording(convert) }
}

/// Numbers as iperf3 reads them.
package enum Values {
    /// C's `atoi`: what can't be read is 0.
    package static func integer(_ text: String) -> Int { Int(Int32(truncatingIfNeeded: CNumber.signed(text, base: 10)?.value ?? 0)) }

    static func decimal(_ text: String) -> Double { CNumber.double(text)?.value ?? 0 }

    /// A number with a unit: `10`, `1.5M`, `64k`.
    ///
    /// - Parameter kilo: 1024 for bytes, 1000 for rates.
    package static func scaled(_ text: String, kilo: Double) throws(ParameterFailure) -> Double {
        guard let (number, rest) = CNumber.double(text) else { throw .unit(text) }
        switch rest.utf8.first {
        case nil: return number
        case UInt8(ascii: "k"), UInt8(ascii: "K"): return number * kilo
        case UInt8(ascii: "m"), UInt8(ascii: "M"): return number * kilo * kilo
        case UInt8(ascii: "g"), UInt8(ascii: "G"): return number * kilo * kilo * kilo
        case UInt8(ascii: "t"), UInt8(ascii: "T"): return number * kilo * kilo * kilo * kilo
        default: throw .unit(text)
        }
    }

    /// The same as a whole number, within what one can be.
    static func count(_ text: String) throws(ParameterFailure) -> Int {
        let number = try scaled(text, kilo: 1024)
        return number.isNaN ? 0 : Int(max(0, min(number, 0x1p62)))
    }

    static func rate(_ text: String) throws(ParameterFailure) -> UInt64 {
        let number = try scaled(text, kilo: 1000)
        return number.isNaN ? 0 : UInt64(max(0, min(number, 0x1p62)))
    }

    /// `RATE/NUMBER`.
    static func divided(_ text: String) -> (rate: String, number: String?) {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(parts[0]), parts.count > 1 ? String(parts[1]) : nil)
    }

    /// `-S`, or `--dscp` where the text says so.
    package static func trafficClass(_ text: String) throws(ParameterFailure) -> Int {
        guard text.hasPrefix("dscp:") else {
            guard let (value, _) = CNumber.signed(text, base: 0), 0...255 ~= value else { throw ParameterFailure(.trafficClass) }
            return value
        }
        let name = String(text.dropFirst(5))
        if let known = DifferentiatedServices.trafficClass(named: name) { return Int(known) }
        if let known = services.first(where: { $0.0 == name.lowercased() }) { return known.1 }
        guard let (value, rest) = CNumber.signed(name, base: 0), rest.isEmpty, 0...63 ~= value else { throw ParameterFailure(.differentiatedServices) }
        return value << 2
    }

    /// Names besides those that everybody has.
    private static let services: [(String, Int)] = [("va", 0xB0), ("lowdelay", 0x10), ("throughput", 0x08), ("reliability", 0x04)]
}
