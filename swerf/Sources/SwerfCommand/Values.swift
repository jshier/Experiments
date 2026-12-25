internal import BytesCommandLine
internal import Darwin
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
    package static func integer(_ text: String) -> Int {
        // Unsafe: C reads the text. Safe: a string comes with the zero after it.
        Int(Int32(truncatingIfNeeded: unsafe strtol(text, nil, 10)))
    }

    static func decimal(_ text: String) -> Double {
        // Unsafe: as above.
        unsafe strtod(text, nil)
    }

    /// A number with a unit: `10`, `1.5M`, `64k`.
    ///
    /// - Parameter kilo: 1024 for bytes, 1000 for rates.
    package static func scaled(_ text: String, kilo: Double) throws(ParameterFailure) -> Double {
        // Unsafe: C reads the text, and tells where the number ends in it. Safe: a string comes with the zero after it, and the end is used only while it's there.
        let (number, suffix): (Double, UInt8?) = text.withCString { start in
            var end: UnsafeMutablePointer<CChar>?
            let number = unsafe strtod(start, &end)
            guard let end = unsafe end, unsafe end != UnsafeMutablePointer(mutating: start) else { return (0, nil) }
            return unsafe (number, UInt8(bitPattern: end.pointee))
        }
        switch suffix {
        case 0: return number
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
            guard let (value, _) = prefixed(text), 0...255 ~= value else { throw ParameterFailure(.trafficClass) }
            return value
        }
        let name = String(text.dropFirst(5))
        if let known = services.first(where: { $0.0 == name.lowercased() }) { return known.1 }
        guard let (value, isWhole) = prefixed(name), isWhole, 0...63 ~= value else { throw ParameterFailure(.differentiatedServices) }
        return value << 2
    }

    /// A number in C's notations: 52, 064, 0x34.
    private static func prefixed(_ text: String) -> (value: Int, isWhole: Bool)? {
        // Unsafe: as in `scaled`.
        text.withCString { start in
            var end: UnsafeMutablePointer<CChar>?
            let value = unsafe strtol(start, &end, 0)
            guard let end = unsafe end, unsafe end != UnsafeMutablePointer(mutating: start) else { return nil }
            return unsafe (value, end.pointee == 0)
        }
    }

    private static let services: [(String, Int)] = [
        ("af11", 0x28), ("af12", 0x30), ("af13", 0x38), ("af21", 0x48), ("af22", 0x50), ("af23", 0x58), ("af31", 0x68), ("af32", 0x70), ("af33", 0x78),
        ("af41", 0x88), ("af42", 0x90), ("af43", 0x98), ("cs0", 0), ("cs1", 0x20), ("cs2", 0x40), ("cs3", 0x60), ("cs4", 0x80), ("cs5", 0xA0), ("cs6", 0xC0),
        ("cs7", 0xE0), ("ef", 0xB8), ("va", 0xB0), ("lowdelay", 0x10), ("throughput", 0x08), ("reliability", 0x04),
    ]
}
